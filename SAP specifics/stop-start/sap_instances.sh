#!/bin/bash
# This script allows you to manage SAP instances and associated databases on a host.
# Created by Daniel Munoz
# For usage information, run:
#   sap_instances.sh help
#   sap_instances.sh [--dry-run] <command> [<option>]
#
# 'errexit' is intentionally NOT enabled: some functions return non-zero to
# signal partial failures and the caller decides what to do.

# Script version
declare -r SCRIPT_NAME="$(basename "$0")"
declare -r SCRIPT_VERSION="2.5.2"
declare -r SCRIPT_DATE="2026-12-18"
# History of changes:
# 2.0.11 - 2026-10-28 - Hosts with only ASCS or SCS instances were not being stopped or started correctly.
# 2.0.12 - 2026-10-28 - Added better message when no sap instances or databases are found.
# 2.1.0  - 2026-11-29 - Refactor: one helper per action instead of ~20 copied blocks (same commands, same order).
#                       Fixes: multiple dialog instances of one SID not started (loop variable reuse),
#                       Content Servers ignored by 'all' stop/start, Oracle listener not handled by
#                       db_stop/db_start <DB>, wrong exit codes in instance_status/system_status/db_status,
#                       'No SAP instances' never detected, SID case/validation, wrong instances in log messages.
#                       New: --dry-run / TESTEXEC=1, lock against parallel runs, sapstartsrv auto-start,
#                       HA cluster warning, log in /var/log with rotation, root check.
# 2.2.0  - 2026-12-18 - Output: every instance shown with its stack and role (ABAP Dialog, JAVA SCS, ...).
#                       instance_list/instance_status/system_status/db_status print one aligned table
#                       after all queries, with a summary line, instead of interleaving sapcontrol calls.
# 2.2.1  - 2026-12-18 - all_stop, all_start and all_restart end with the all_status output.
# 2.3.0  - 2026-12-18 - Diagnostics Agents (SMDA, e.g. DAA) handled as SAP systems: system_* commands and
#                       'all' (stopped first, started last). New instance_stop/instance_start/instance_restart
#                       <SID> <SN> for a single instance, followed by its status.
# 2.3.1  - 2026-12-18 - system_stop, system_start and system_restart end with the status of the system(s).
# 2.4.0  - 2026-12-18 - Final status check after instance_*, system_* and all_* stop/start/restart: rc=1 if
#                       anything is not STOPPED (after a stop) or not RUNNING (after a start/restart).
# 2.4.1  - 2026-12-18 - Test mode: one banner at the start and one at the end instead of a
#                       "[TEST MODE] Not executed" line after every command.
# 2.5.0  - 2026-12-18 - Readable output: run header/footer, short timestamps, '###' sections, '>>>' steps,
#                       commands indented under their step, ' OK '/' !! ' results with duration.
#                       Command output (R3trans, sapcontrol, cleanipc...) only shown on error (VERBOSE=1: always).
#                       Colours on an interactive terminal only (USE_COLOR=auto|always|never); log file stays plain.
# 2.5.1  - 2026-12-18 - "No database instances found" -> "No non-HANA databases found" (HANA is handled as an instance).
# 2.5.2  - 2026-12-18 - all_stop/all_start/all_restart/all_status skip the database step silently when the host
#                       has no non-HANA database (no misleading "no database" messages on HANA-only systems).

# ---------------------------------------------------------------------------
# Configuration (can be overridden with environment variables)
# ---------------------------------------------------------------------------
# Test mode: 1 = commands that change state are only printed, 0 = normal operation
declare testexec="${TESTEXEC:-0}"
declare -r SAPSERVICES_FILE="${SAPSERVICES_FILE:-/usr/sap/sapservices}"
declare -r SAPHOSTCTRL="${SAPHOSTCTRL:-/usr/sap/hostctrl/exe/saphostctrl}"
declare -r LOG_FILE="${SAP_INSTANCES_LOG:-/var/log/sap_instances.log}"
declare -r LOG_MAX_BYTES="${SAP_INSTANCES_LOG_MAX_BYTES:-10485760}"   # 10 MB, one rotated copy (.1)
declare -r LOCK_FILE="${SAP_INSTANCES_LOCK:-/var/lock/sap_instances.lock}"
declare -r SAPCONTROL_TIMEOUT="${SAPCONTROL_TIMEOUT:-900}"            # StartWait/StopWait timeout (s)
declare -r SAPCONTROL_DELAY="${SAPCONTROL_DELAY:-10}"                 # StartWait/StopWait delay (s)
declare -r R3TRANS_RETRIES="${R3TRANS_RETRIES:-30}"
declare -r R3TRANS_WAIT="${R3TRANS_WAIT:-20}"
declare -r SAPSTARTSRV_WAIT="${SAPSTARTSRV_WAIT:-60}"                 # max wait for sapstartsrv (s)
declare -r HA_ABORT="${HA_ABORT:-0}"                                  # 1 = abort if instance is HA-controlled
declare -r VERBOSE="${VERBOSE:-0}"                                    # 1 = always show command output
declare -r USE_COLOR="${USE_COLOR:-auto}"                             # auto = only on an interactive terminal

# Some commands executed through 'su -' complain when TERM is not set (Ansible/Salt runs)
export TERM="${TERM:-xterm-256color}"

# ---------------------------------------------------------------------------
# Global data
# ---------------------------------------------------------------------------
# One entry per instance found in sapservices, same index in every array, in file order
declare -a I_SID=() I_PROF=() I_TYPE=() I_NR=() I_HOST=()
declare -a DB_SYSTEMS=()
declare DB_LIST_RAW=""
declare -i sap_instances_found=0 sap_systems_found=0 db_systems_found=0
declare -A DB_CONNECTIVITY_OK=()
# Counters of the status tables printed (instances and databases), used by the final status check
declare -i STAT_RUNNING=0 STAT_STOPPED=0 STAT_OTHER=0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# Output layout (text always starts at column 14):
#   15:01:02 ### Section (system, database group, status table)
#   15:01:02 >>> Step (stop/start of one instance or database)
#                $ command being executed
#                | command output (only on error or with VERBOSE=1)
#   15:01:04     information
#   15:01:04  OK result
#   15:01:04  !  Warning: ...
#   15:01:04  !! Error: ...
declare C_BOLD="" C_OK="" C_ERR="" C_WARN="" C_STEP="" C_DIM="" C_RESET=""
declare -r RULE="=========================================================================="
ts()      { date +%H:%M:%S; }
log()     { echo "$(ts)     $*"; }
section() { echo ""; echo "${C_BOLD}$(ts) ### $*${C_RESET}"; }
step()    { echo "${C_STEP}$(ts) >>> $*${C_RESET}"; }
cmdline() { echo "${C_DIM}             \$ $*${C_RESET}"; }
ok()      { echo "${C_OK}$(ts)  OK $*${C_RESET}"; }
warn()    { echo "${C_WARN}$(ts)  !  Warning: $*${C_RESET}"; }
err()     { echo "${C_ERR}$(ts)  !! Error: $*${C_RESET}"; }
# Result of a stop/start: not printed in test mode (nothing was executed)
done_ok() { (( testexec )) || ok "$*"; }
# Command output, indented under its command
show_output(){ [[ -n "$1" ]] && sed 's/^/             | /' <<<"$1"; return 0; }
fmt_dur(){ local s=$1; if (( s >= 60 )); then echo "$(( s / 60 ))m $(( s % 60 ))s"; else echo "${s}s"; fi; }
# Light separator between the actions and the final status
divider(){ echo ""; echo "${C_BOLD}---------- $* ----------${C_RESET}"; }

setup_colors(){
    if [[ "$USE_COLOR" == "always" || ( "$USE_COLOR" == "auto" && -t 1 ) ]]; then
        C_BOLD=$'\e[1m'; C_OK=$'\e[1;32m'; C_ERR=$'\e[1;31m'; C_WARN=$'\e[1;33m'
        C_STEP=$'\e[1;36m'; C_DIM=$'\e[2m'; C_RESET=$'\e[0m'
    fi
}

function_script_version(){
    echo "${SCRIPT_NAME} version ${SCRIPT_VERSION} (${SCRIPT_DATE})"
}

# Returns 0 if $1 is contained in the remaining arguments
in_list(){
    local needle="$1" item; shift
    for item in "$@"; do [[ "$item" == "$needle" ]] && return 0; done
    return 1
}

# Empty / all / None (Salt pillar) -> ALL, otherwise upper case SID
normalize_target(){
    local t="${1^^}"
    [[ -z "$t" || "$t" == "ALL" || "$t" == "NONE" ]] && t="ALL"
    echo "$t"
}

# Stack and role of an instance type
function_instance_type(){
    case $1 in
        D)       echo "ABAP Dialog" ;;
        DVEBMGS) echo "ABAP Central Instance" ;;
        ASCS)    echo "ABAP ASCS" ;;
        SCS)     echo "JAVA SCS" ;;
        J)       echo "JAVA Server" ;;
        C)       echo "Content Server" ;;
        SMDA)    echo "Diagnostics Agent" ;;
        HDB)     echo "HANA Database" ;;
        *)       echo "Unknown" ;;
    esac
}

# Instance name as in the profile, e.g. D01, ASCS00
inst_name(){ echo "${I_TYPE[$1]}${I_NR[$1]}"; }

# Human readable instance label for log lines: PRD ABAP Dialog D01 (vhprdpas)
inst_label(){
    local n=$1
    echo "${I_SID[n]} $(function_instance_type "${I_TYPE[n]}") $(inst_name "$n") (${I_HOST[n]})"
}

# Aligns tab separated lines from stdin into columns; the first line is the header
print_table(){
    awk -F'\t' '
        { for (i = 1; i <= NF; i++) { cell[NR, i] = $i; if (length($i) > w[i]) w[i] = length($i) }
          if (NF > nf) nf = NF; rows = NR }
        END {
            for (r = 1; r <= rows; r++) {
                line = ""
                for (i = 1; i <= nf; i++) line = line sprintf("%-" (w[i] + 2) "s", cell[r, i])
                sub(/ +$/, "", line); print "             " line
                if (r == 1) { total = 2 * (nf - 1); for (i = 1; i <= nf; i++) total += w[i]
                              sep = ""; for (k = 1; k <= total; k++) sep = sep "-"; print "             " sep }
            }
        }'
}

# Indexes of the instances of a target (ALL or SID), regular instances first, SMDA last.
# $2 = 1 to include SMDA (Diagnostics Agent) instances
target_instances(){
    local target=$1 with_smda=${2:-1} n pass out=()
    for pass in main daa; do
        [[ "$pass" == "daa" ]] && (( ! with_smda )) && continue
        for (( n=0; n<${#I_SID[@]}; n++ )); do
            [[ "$pass" == "main" && "${I_TYPE[n]}" == "SMDA" ]] && continue
            [[ "$pass" == "daa"  && "${I_TYPE[n]}" != "SMDA" ]] && continue
            [[ "$target" == "ALL" || "${I_SID[n]}" == "$target" ]] && out+=("$n")
        done
    done
    echo "${out[@]}"
}

# GetProcessList exit code -> status text
status_text(){
    case $1 in
        3)   echo "RUNNING" ;;
        4)   echo "STOPPED" ;;
        0|2) echo "PARTIALLY RUNNING" ;;
        *)   echo "UNKNOWN (sapstartsrv down)" ;;
    esac
}

# Runs a command as <sid>adm that CHANGES state: printed, skipped in test mode
run_sidadm(){
    local user="${1,,}adm" cmd="$2" out rc
    cmdline "su - ${user} -c \"${cmd}\""
    (( testexec )) && return 0
    out=$(su - "$user" -c "$cmd" 2>&1); rc=$?
    (( rc != 0 || VERBOSE )) && show_output "$out"
    return $rc
}

# Runs a read-only command as <sid>adm (also executed in test mode)
query_sidadm(){
    local user="${1,,}adm" cmd="$2"
    su - "$user" -c "$cmd"
}

# Runs a saphostctrl command that CHANGES state: printed, skipped in test mode
run_hostctrl(){
    local out rc
    cmdline "${SAPHOSTCTRL} $*"
    (( testexec )) && return 0
    out=$("$SAPHOSTCTRL" "$@" 2>&1); rc=$?
    (( rc != 0 || VERBOSE )) && show_output "$out"
    return $rc
}

# Unique SIDs (file order) having at least one instance of the given types
systems_with_types(){
    local n out=()
    for (( n=0; n<${#I_SID[@]}; n++ )); do
        if in_list "${I_TYPE[n]}" "$@" && ! in_list "${I_SID[n]}" "${out[@]}"; then
            out+=("${I_SID[n]}")
        fi
    done
    echo "${out[@]}"
}

# All SIDs (file order), with or without SMDA
sap_sids(){ systems_with_types D DVEBMGS ASCS SCS J C HDB SMDA; }
all_instance_sids(){ systems_with_types D DVEBMGS ASCS SCS J C HDB SMDA; }

# ---------------------------------------------------------------------------
# Discovery
# ---------------------------------------------------------------------------
function_find_sap_instances(){
    if [[ ! -f "$SAPSERVICES_FILE" ]]; then
        err "${SAPSERVICES_FILE} file not found. Can not detect SAP instances."
        return 1
    fi
    local line
    local re='/usr/sap/([A-Za-z0-9]{3})/SYS/profile/([A-Za-z0-9]{3,5})_(DVEBMGS|ASCS|SCS|SMDA|HDB|D|J|C)([0-9]{2})_([A-Za-z0-9-]+)'
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ "$line" =~ $re ]]; then
            I_SID+=("${BASH_REMATCH[1]}")
            I_PROF+=("${BASH_REMATCH[2]}")
            I_TYPE+=("${BASH_REMATCH[3]}")
            I_NR+=("${BASH_REMATCH[4]}")
            I_HOST+=("${BASH_REMATCH[5]}")
            sap_instances_found=1
            sap_systems_found=1
        fi
    done < "$SAPSERVICES_FILE"
    (( sap_instances_found )) || return 1
}

function_find_db_systems(){
    if [[ ! -x "$SAPHOSTCTRL" ]]; then
        err "${SAPHOSTCTRL} not found or not executable. Can not detect database instances."
        return 1
    fi
    # Cached: every later DB lookup uses this output instead of calling saphostctrl again
    DB_LIST_RAW=$("$SAPHOSTCTRL" -function ListDatabaseSystems 2>&1 | grep "Database name")
    [[ -z "$DB_LIST_RAW" ]] && return 1
    local line db_sid
    while IFS= read -r line; do
        db_sid=$(awk -F', ' '{print $1}' <<<"$line" | awk '{print $3}')
        if [[ -n "$db_sid" && "$db_sid" != *@* ]] && ! in_list "$db_sid" "${DB_SYSTEMS[@]}"; then
            DB_SYSTEMS+=("$db_sid")
        fi
    done <<< "$DB_LIST_RAW"
    (( ${#DB_SYSTEMS[@]} )) && db_systems_found=1
    (( db_systems_found )) || return 1
}

function_load_config(){
    local sap_rc=0 db_rc=0
    function_find_sap_instances || sap_rc=1
    function_find_db_systems || db_rc=1
    if (( sap_rc && db_rc )); then
        err "No SAP instances (${SAPSERVICES_FILE}) or database systems (saphostctrl) found on this host."
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Help
# ---------------------------------------------------------------------------
function_display_help(){
cat <<EOF
Usage:
  ${0} [--dry-run] <command> [<options>]

  --dry-run    Test mode: commands that change state are only printed (same as TESTEXEC=1)

SAP instance commands:
  instance_list [<SID>|all|<empty>]
    Lists all SAP instances found on the host
  instance_status [detail|<SID>|all|<empty>]
    Shows the status of SAP instances for the given SID or all instances. 'detail' = instance_status_det all
  instance_status_det [<SID>|all|<empty>]
    Shows the detailed process list of SAP instances
  instance_version [<SID>|all|<empty>]
    Shows the version of SAP instances found on the host for the given SID or all instances
  instance_stop <SID> <SN>
    Stops a single instance, e.g. instance_stop PRD 01. Ends with the status of the instance.
  instance_start <SID> <SN>
    Starts a single instance (ABAP application servers wait for R3trans -d first)
  instance_restart <SID> <SN>
    Stops and starts a single instance
  system_status [<SID>|all|<empty>]
    Shows the status of the SAP systems (all instances of each SID)
  system_stop <SID|all>
    Stops SAP systems found on the host without the database. HANA instances found in sapservices are
    stopped as part of the system stop. Order: Diagnostics Agent (SMDA), JAVA (J, SCS), ABAP (D, DVEBMGS, ASCS),
    Content Server, HDB.
  system_start <SID|all>
    Starts SAP systems found on the host without the database. Order: HDB, ABAP (ASCS, DVEBMGS, D after a
    successful R3trans -d), JAVA (SCS, J), Content Server, Diagnostics Agent (SMDA).
  system_restart <SID|all>
    Restarts SAP systems found on the host without the database.
    system_stop, system_start and system_restart end with the status of the system(s).

Database commands:
  db_list
    Lists all database systems found on the host.
  db_status [<DBNAME>|all|<empty>]
    Shows the status of database instances found on the host
  db_stop <DBNAME|all>
    Stops database instances (with 'all', HANA databases are skipped: they are stopped as instances)
  db_start <DBNAME|all>
    Starts database instances (with 'all', HANA databases are skipped: they are started as instances)
  db_restart <DBNAME|all>
    Restarts database instances
  db_type <DBNAME>
    Shows the type of a database

Combined commands:
  all_stop [<SID>|all|<empty>]
    Stops all instances -including HANA instances- and non-HANA databases found on the host, or only the
    instances and the database with the given SID
  all_start [<SID>|all|<empty>]
    Starts all instances -including HANA instances- and non-HANA databases found on the host, or only the
    instances and the database with the given SID
  all_restart [<SID>|all|<empty>]
    Restarts all instances -including HANA instances- and non-HANA databases found on the host
    all_stop, all_start and all_restart end with the all_status output.
    After any stop/start/restart (instance_*, system_*, all_*) a final check sets rc=1 if anything is not
    STOPPED (after a stop) or not RUNNING (after a start/restart).
  all_status [<SID>|all|<empty>]
    Shows system and database status

Other commands:
  version    Shows the version of this script
  help       Shows this help message

Environment variables: TESTEXEC, SAP_INSTANCES_LOG, SAP_INSTANCES_LOCK, SAPCONTROL_TIMEOUT, SAPCONTROL_DELAY,
  R3TRANS_RETRIES, R3TRANS_WAIT, SAPSTARTSRV_WAIT, HA_ABORT (1 = abort when an instance is HA-controlled),
  VERBOSE (1 = always show command output), USE_COLOR (auto|always|never)

Examples:
    ${0} instance_list
    ${0} instance_status <SID>
    ${0} --dry-run system_stop all
    ${0} system_restart <SID>
    ${0} instance_restart <SID> <SN>
    ${0} db_status
    ${0} db_stop <DBNAME>
    ${0} all_stop all
EOF
}

# ---------------------------------------------------------------------------
# SAP instance building blocks
# ---------------------------------------------------------------------------
# GetProcessList exit code of instance n (read-only)
instance_rc(){
    local n=$1
    query_sidadm "${I_SID[n]}" "sapcontrol -nr ${I_NR[n]} -function GetProcessList" >/dev/null 2>&1
}

# Starts sapstartsrv if it does not answer (e.g. after an OS reboot)
ensure_sapstartsrv(){
    local n=$1 rc
    instance_rc "$n"; rc=$?
    (( rc != 1 )) && return 0
    warn "sapstartsrv is not reachable. Starting it..."
    if ! run_sidadm "${I_SID[n]}" "sapcontrol -nr ${I_NR[n]} -function StartService ${I_SID[n]}"; then
        err "Unable to start sapstartsrv for $(inst_label "$n")"
        return 1
    fi
    (( testexec )) && return 0
    local waited=0
    while (( waited < SAPSTARTSRV_WAIT )); do
        sleep 5; (( waited += 5 ))
        instance_rc "$n"; rc=$?
        if (( rc != 1 )); then
            log "sapstartsrv is now available."
            return 0
        fi
    done
    err "sapstartsrv of $(inst_label "$n") not available after ${SAPSTARTSRV_WAIT}s"
    return 1
}

# Warns (or aborts with HA_ABORT=1) if the instance is controlled by a cluster
check_ha(){
    local n=$1 out
    [[ "${I_TYPE[n]}" == "HDB" ]] && return 0
    out=$(query_sidadm "${I_SID[n]}" "sapcontrol -nr ${I_NR[n]} -function HAGetFailoverConfig" 2>/dev/null)
    if grep -qiE 'HAActive:[[:space:]]*TRUE' <<<"$out"; then
        if (( HA_ABORT )); then
            err "$(inst_label "$n") is controlled by an HA cluster (HAActive=TRUE). Aborting (HA_ABORT=1)."
            return 1
        fi
        warn "$(inst_label "$n") is controlled by an HA cluster (HAActive=TRUE). Stopping/starting it outside the cluster may trigger a failover."
    fi
    return 0
}

# R3trans -d until the DB answers. Checked once per SID and execution.
check_db_connectivity(){
    local sid=$1 k
    [[ -n "${DB_CONNECTIVITY_OK[$sid]}" ]] && return 0
    local retries=$R3TRANS_RETRIES
    (( testexec )) && retries=1
    local out=""
    for (( k=1; k<=retries; k++ )); do
        out=$(query_sidadm "$sid" "R3trans -d" 2>&1)
        if (( $? == 0 )); then
            log "R3trans -d: database connection OK$( (( k > 1 )) && echo " (attempt $k)")"
            (( VERBOSE )) && show_output "$out"
            DB_CONNECTIVITY_OK[$sid]=1
            return 0
        fi
        if (( testexec )); then
            warn "R3trans -d failed for ${sid}. A real start would retry for up to $(( R3TRANS_RETRIES * R3TRANS_WAIT ))s and then abort."
            DB_CONNECTIVITY_OK[$sid]=1
            return 0
        fi
        if (( k < retries )); then
            warn "R3trans -d failed (attempt $k/$retries). Retrying in ${R3TRANS_WAIT}s..."
            sleep "$R3TRANS_WAIT"
        fi
    done
    err "R3trans -d failed $retries times: no database connection for ${sid}. Startup skipped."
    show_output "$out"
    return 1
}

function_cleanipc(){
    local sid=$1 nr=$2
    if ! run_sidadm "$sid" "cleanipc ${nr} remove"; then
        warn "cleanipc (shared memory/semaphores) failed for ${sid} instance ${nr}"
    fi
    return 0
}

# Stops or starts instance n
instance_action(){
    local action=$1 n=$2
    local sid="${I_SID[n]}" nr="${I_NR[n]}" type="${I_TYPE[n]}"
    local verb past fn t0 rc hint=""
    if [[ "$action" == "stop" ]]; then
        verb="Stop"; past="Stopped"; fn="StopWait ${SAPCONTROL_TIMEOUT} ${SAPCONTROL_DELAY}"
    else
        verb="Start"; past="Started"; fn="StartWait ${SAPCONTROL_TIMEOUT} ${SAPCONTROL_DELAY}"
    fi
    step "${verb} $(inst_label "$n")"
    ensure_sapstartsrv "$n" || return 1
    check_ha "$n" || return 1
    if [[ "$action" == "start" && ( "$type" == "D" || "$type" == "DVEBMGS" ) ]]; then
        check_db_connectivity "$sid" || return 1
    fi
    t0=$SECONDS
    run_sidadm "$sid" "sapcontrol -nr ${nr} -function ${fn}"; rc=$?
    if (( rc != 0 )); then
        (( rc == 2 )) && hint=", timeout ${SAPCONTROL_TIMEOUT}s"
        err "${verb} failed after $(fmt_dur $(( SECONDS - t0 ))) (sapcontrol rc=${rc}${hint}): $(inst_label "$n")"
        return 1
    fi
    [[ "$action" == "stop" ]] && function_cleanipc "$sid" "$nr"
    done_ok "${past} in $(fmt_dur $(( SECONDS - t0 )))"
    return 0
}

# run_types <stop|start> <SID|ALL> <type>... : acts on matching instances, type order first, then file order.
# Stops at the first error (an ASCS/DB must not be stopped while the application is still up).
run_types(){
    local action=$1 target=$2 t n; shift 2
    for t in "$@"; do
        for (( n=0; n<${#I_SID[@]}; n++ )); do
            [[ "${I_TYPE[n]}" == "$t" ]] || continue
            [[ "$target" == "ALL" || "${I_SID[n]}" == "$target" ]] || continue
            instance_action "$action" "$n" || return 1
        done
    done
}

# ---------------------------------------------------------------------------
# SAP instance commands
# ---------------------------------------------------------------------------
function_instance_list(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_instances_found )); then
        log "No SAP instances found."
        return 0
    fi
    local n idx; idx=$(target_instances "$target")
    section "SAP instances on $(hostname)"
    {
        printf 'SID\tTYPE\tINSTANCE\tHOST\tPROFILE\n'
        for n in $idx; do
            printf '%s\t%s\t%s\t%s\t%s\n' "${I_SID[n]}" "$(function_instance_type "${I_TYPE[n]}")" \
                "$(inst_name "$n")" "${I_HOST[n]}" "${I_PROF[n]}_$(inst_name "$n")_${I_HOST[n]}"
        done
    } | print_table
    log "$(wc -w <<<"$idx") instance(s)"
}

# One status block: queries every instance first, then prints the table and a summary.
# $1 = target, $2 = 1 to include SMDA, $3 = block title
status_block(){
    status_block_idx "$(target_instances "$1" "$2")" "$3"
}

# Same for an explicit list of instance indexes. $1 = indexes, $2 = block title
status_block_idx(){
    local idx=$1 title=$2 n rc
    local -A st=()
    local -i running=0 stopped=0 partial=0 unknown=0
    [[ -z "$idx" ]] && return 0
    section "${title}"
    log "Querying $(wc -w <<<"$idx") instance(s) with 'sapcontrol -function GetProcessList'..."
    for n in $idx; do
        instance_rc "$n"; rc=$?
        st[$n]=$rc
        case $rc in 3) running+=1 ;; 4) stopped+=1 ;; 0|2) partial+=1 ;; *) unknown+=1 ;; esac
    done
    {
        printf 'SID\tTYPE\tINSTANCE\tHOST\tSTATUS\n'
        for n in $idx; do
            printf '%s\t%s\t%s\t%s\t%s\n' "${I_SID[n]}" "$(function_instance_type "${I_TYPE[n]}")" \
                "$(inst_name "$n")" "${I_HOST[n]}" "$(status_text "${st[$n]}")"
        done
    } | print_table
    log "Summary: ${running} running, ${stopped} stopped, ${partial} partially running, ${unknown} unknown"
    STAT_RUNNING+=running; STAT_STOPPED+=stopped; STAT_OTHER+=partial+unknown
    (( stopped + partial + unknown == 0 ))
}

function_instance_status(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_instances_found )); then
        log "No SAP instances found."
        return 0
    fi
    if [[ -z "$(target_instances "$target")" ]]; then
        err "Instance SID '${target}' not found"
        return 1
    fi
    status_block "$target" 1 "SAP instance status on $(hostname)"
}

function_instance_status_det(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_instances_found )); then
        log "No SAP instances found."
        return 0
    fi
    local n idx; idx=$(target_instances "$target")
    if [[ -z "$idx" ]]; then
        err "Instance SID '${target}' not found"
        return 1
    fi
    for n in $idx; do
        section "$(inst_label "$n")"
        cmdline "su - ${I_SID[n],,}adm -c \"sapcontrol -nr ${I_NR[n]} -function GetProcessList\""
        query_sidadm "${I_SID[n]}" "sapcontrol -nr ${I_NR[n]} -function GetProcessList" 2>&1 | sed 's/^/             /'
    done
    status_block "$target" 1 "SAP instance status on $(hostname)"
}

function_instance_version(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_instances_found )); then
        log "No SAP instances found."
        return 0
    fi
    local n idx; idx=$(target_instances "$target")
    if [[ -z "$idx" ]]; then
        err "Instance ${target} not found"
        return 1
    fi
    for n in $idx; do
        section "$(inst_label "$n")"
        cmdline "su - ${I_SID[n],,}adm -c \"sapcontrol -nr ${I_NR[n]} -function GetVersionInfo\""
        query_sidadm "${I_SID[n]}" "sapcontrol -nr ${I_NR[n]} -function GetVersionInfo" 2>&1 | sed 's/^/             /'
    done
}

# Status of the SAP systems (Diagnostics Agents included)
function_system_status(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_systems_found )); then
        log "No SAP Systems found."
        return 0
    fi
    local title="SAP system status on $(hostname)"
    [[ "$target" != "ALL" ]] && title="SAP system ${target} status on $(hostname)"
    status_block "$target" 1 "$title"
}

# Index of the instance <SID> <SN>; returns 1 if not found
find_instance(){
    local sid=$1 nr=$2 n
    for (( n=0; n<${#I_SID[@]}; n++ )); do
        [[ "${I_SID[n]}" == "$sid" && "${I_NR[n]}" == "$nr" ]] && { echo "$n"; return 0; }
    done
    return 1
}

# instance_stop / instance_start / instance_restart <SID> <SN>
function_instance_action(){
    local action=$1 sid=$2 nr=$3 n
    if ! n=$(find_instance "$sid" "$nr"); then
        local m names=()
        for m in $(target_instances "$sid"); do names+=("$(inst_name "$m")"); done
        err "Instance number ${nr} of ${sid} not found on this host. Instances of ${sid}: ${names[*]:-none}"
        return 1
    fi
    section "Instance ${sid} $(inst_name "$n")"
    case "$action" in
        stop|start) instance_action "$action" "$n" ;;
        restart)    instance_action stop "$n" && instance_action start "$n" ;;
    esac
}

function_system_stop(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_systems_found )); then
        log "No SAP Systems found."
        return 0
    fi
    local sid
    if [[ "$target" == "ALL" ]]; then
        for sid in $(systems_with_types SMDA); do
            section "Diagnostics Agent $sid"
            run_types stop "$sid" SMDA || return 1
        done
        for sid in $(systems_with_types J SCS); do
            section "JAVA system $sid"
            run_types stop "$sid" J SCS || return 1
        done
        for sid in $(systems_with_types D DVEBMGS ASCS); do
            section "ABAP system $sid"
            run_types stop "$sid" D DVEBMGS ASCS || return 1
        done
        for sid in $(systems_with_types C); do
            section "Content Server $sid"
            run_types stop "$sid" C || return 1
        done
        for sid in $(systems_with_types HDB); do
            section "HANA system $sid"
            run_types stop "$sid" HDB || return 1
        done
    else
        section "SAP system $target"
        run_types stop "$target" SMDA J D DVEBMGS SCS ASCS C HDB || return 1
    fi
}

function_system_start(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_systems_found )); then
        log "No SAP Systems found."
        return 0
    fi
    local sid
    if [[ "$target" == "ALL" ]]; then
        for sid in $(systems_with_types HDB); do
            section "HANA system $sid"
            run_types start "$sid" HDB || return 1
        done
        for sid in $(systems_with_types D DVEBMGS ASCS); do
            section "ABAP system $sid"
            run_types start "$sid" ASCS DVEBMGS D || return 1
        done
        for sid in $(systems_with_types J SCS); do
            section "JAVA system $sid"
            run_types start "$sid" SCS J || return 1
        done
        for sid in $(systems_with_types C); do
            section "Content Server $sid"
            run_types start "$sid" C || return 1
        done
        for sid in $(systems_with_types SMDA); do
            section "Diagnostics Agent $sid"
            run_types start "$sid" SMDA || return 1
        done
    else
        section "SAP system $target"
        run_types start "$target" HDB ASCS SCS C DVEBMGS D J SMDA || return 1
    fi
}

function_system_restart(){
    if (( ! sap_systems_found )); then
        log "No SAP Systems found."
        return 0
    fi
    if ! function_system_stop "$1"; then
        err "Failed to stop system $1. Aborting restart."
        return 1
    fi
    if ! function_system_start "$1"; then
        err "Failed to start system $1 after stopping."
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Database commands
# ---------------------------------------------------------------------------
db_type_friendly_name(){
    case $1 in
        hdb)     echo "SAP HANA" ;;
        ora)     echo "Oracle" ;;
        db2)     echo "IBM DB2" ;;
        syb)     echo "SAP ASE (Sybase)" ;;
        ada|sap) echo "SAP MaxDB" ;;
        *)       echo "Unknown" ;;
    esac
}

function_db_type(){
    if (( ! db_systems_found )); then
        log "No non-HANA databases found."
        return 1
    fi
    local db_name="${1^^}" line type
    if [[ -z "$db_name" || ( ${#db_name} -ne 3 && "$db_name" != *@* ) ]]; then
        err "Database name not supplied or not having exactly 3 characters"
        return 1
    fi
    line=$(grep -E "Database name: ${db_name}(,|[[:space:]]|$)" <<<"$DB_LIST_RAW" | head -1)
    if [[ -z "$line" || "$line" != *"Type: "* ]]; then
        err "Unable to find database '${db_name}' in saphostctrl output"
        return 1
    fi
    type="${line#*Type: }"
    echo "${type%%,*}"
}

function_db_list(){
    if (( ! db_systems_found )); then
        log "No non-HANA databases found."
        return 0
    fi
    local db
    for db in "${DB_SYSTEMS[@]}"; do
        echo "$db : $(db_type_friendly_name "$(function_db_type "$db")")"
    done
}

# Exit code 1 if a database is not running or its status can not be read.
# Queries every database first, then prints one table (and saphostctrl details for the ones not running).
function_db_status(){
    if (( ! db_systems_found )); then
        log "No non-HANA databases found."
        return 0
    fi
    local target; target=$(normalize_target "$1")
    local dbs=() db db_type out rc status status_rc=0
    local -A d_type=() d_status=() d_detail=()
    local -i running=0 other=0 db_stopped=0
    if [[ "$target" == "ALL" ]]; then dbs=("${DB_SYSTEMS[@]}"); else dbs=("$target"); fi
    section "Database status on $(hostname)"
    log "Querying ${#dbs[@]} database(s) with 'saphostctrl -function GetDatabaseStatus'..."
    for db in "${dbs[@]}"; do
        if ! db_type=$(function_db_type "$db"); then
            d_type[$db]="?"; d_status[$db]="UNKNOWN (type not found)"; d_detail[$db]="$db_type"
            other+=1; continue
        fi
        d_type[$db]=$(db_type_friendly_name "$db_type")
        out=$("$SAPHOSTCTRL" -function GetDatabaseStatus -dbname "$db" -dbtype "$db_type" 2>&1); rc=$?
        status=$(grep -m1 -iE 'Database Status:' <<<"$out" | sed -E 's/.*Database Status:[[:space:]]*//I; s/[[:space:]]*$//')
        if (( rc != 0 )); then
            d_status[$db]="UNKNOWN (saphostctrl rc=$rc)"; d_detail[$db]="$out"; other+=1
        elif [[ "${status,,}" == "running" ]]; then
            d_status[$db]="RUNNING"; running+=1
        else
            d_status[$db]="${status^^}"; [[ -z "$status" ]] && d_status[$db]="UNKNOWN"
            d_detail[$db]="$out"; other+=1
            [[ "${status,,}" == "stopped" ]] && db_stopped+=1
        fi
    done
    {
        printf 'DATABASE\tTYPE\tSTATUS\n'
        for db in "${dbs[@]}"; do printf '%s\t%s\t%s\n' "$db" "${d_type[$db]}" "${d_status[$db]}"; done
    } | print_table
    for db in "${dbs[@]}"; do
        [[ -n "${d_detail[$db]}" ]] || continue
        log "Details for ${db}:"
        show_output "${d_detail[$db]}"
    done
    log "Summary: ${running} running, ${other} not running or unknown"
    STAT_RUNNING+=running; STAT_STOPPED+=db_stopped; STAT_OTHER+=other-db_stopped
    (( other == 0 )) || status_rc=1
    return $status_rc
}

function_oracle_listener(){
    if [[ $# -ne 2 ]]; then
        err "Usage: function_oracle_listener <SID> <check|start|stop>"
        return 1
    fi
    local SID="${1^^}" ACTION="${2,,}" ORA_USER LISTENER_NAME
    case "$ACTION" in
        check|start|stop) ;;
        *) err "Invalid action '$ACTION'"; return 1 ;;
    esac
    if [[ ! "$SID" =~ ^[A-Z0-9]{3}$ ]]; then
        err "SID must be exactly 3 alphanumeric characters"
        return 2
    fi
    ORA_USER="ora${SID,,}"
    # Listener name from listener.ora, 'LISTENER' if not found
    LISTENER_NAME=$(su - "$ORA_USER" -c "grep -iE '^[[:blank:]]*[[:alpha:]_][[:alnum:]_]*[[:blank:]]*=[[:blank:]]*\$' \"\$ORACLE_HOME/network/admin/listener.ora\" | grep -vi '^[[:blank:]]*SID' | awk -F= '{gsub(/[[:blank:]]/, \"\", \$1); print \$1}' | head -1")
    [[ -z "$LISTENER_NAME" ]] && LISTENER_NAME="LISTENER"
    local cmd="lsnrctl ${ACTION/check/status} ${LISTENER_NAME}" out rc
    cmdline "su - ${ORA_USER} -c \"${cmd}\""
    if [[ "$ACTION" == "check" ]]; then
        su - "$ORA_USER" -c "$cmd"
        return
    fi
    (( testexec )) && return 0
    out=$(su - "$ORA_USER" -c "$cmd" 2>&1); rc=$?
    (( rc != 0 || VERBOSE )) && show_output "$out"
    return $rc
}

# db_action <stop|start> <DBNAME> : one database, with -force retry and Oracle listener
db_action(){
    local action=$1 db_name=$2 db_type fn verb past t0 forced=""
    if [[ "$action" == "stop" ]]; then fn="StopDatabase"; verb="Stop"; past="stopped"; else fn="StartDatabase"; verb="Start"; past="started"; fi
    if ! db_type=$(function_db_type "$db_name"); then
        echo "$db_type"
        err "Unable to determine database type for $db_name"
        return 1
    fi
    step "${verb} database ${db_name} ($(db_type_friendly_name "$db_type"))"
    t0=$SECONDS
    if ! run_hostctrl -function "$fn" -dbname "$db_name" -dbtype "$db_type"; then
        warn "${fn} failed. Retrying with -force..."
        if ! run_hostctrl -function "$fn" -dbname "$db_name" -dbtype "$db_type" -force; then
            err "${verb} of database ${db_name} failed, also with -force"
            return 1
        fi
        forced=" (with -force)"
    fi
    # Oracle listeners are not stopped/started by saphostctrl
    if [[ "$db_type" == "ora" ]]; then
        function_oracle_listener "$db_name" "$action" || warn "Oracle listener ${action} for ${db_name} returned an error"
    fi
    done_ok "Database ${past} in $(fmt_dur $(( SECONDS - t0 )))${forced}"
    return 0
}

function_db_stop_start(){
    local action=$1 db_name; db_name=$(normalize_target "$2")
    if (( ! db_systems_found )); then
        log "No non-HANA databases found to ${action}."
        return 0
    fi
    if [[ "$db_name" != "ALL" ]]; then
        section "Database $db_name"
        db_action "$action" "$db_name"
        return $?
    fi
    section "Databases"
    local db db_type exit_rc=0
    for db in "${DB_SYSTEMS[@]}"; do
        db_type=$(function_db_type "$db" 2>/dev/null)
        if [[ "$db_type" == "hdb" ]]; then
            log "Database $db is HANA: handled as an SAP instance, skipped here."
            continue
        fi
        db_action "$action" "$db" || exit_rc=1
    done
    return $exit_rc
}
function_db_stop(){  function_db_stop_start stop "$1"; }
function_db_start(){ function_db_stop_start start "$1"; }

function_db_restart(){
    if (( ! db_systems_found )); then
        log "No non-HANA databases found to restart."
        return 0
    fi
    function_db_stop "$1" || return 1
    function_db_start "$1" || return 1
}

# ---------------------------------------------------------------------------
# Combined commands
# ---------------------------------------------------------------------------
# Non-HANA databases of the host (HANA is stopped/started as an SAP instance)
non_hana_dbs(){
    local db out=()
    for db in "${DB_SYSTEMS[@]}"; do
        [[ "$(function_db_type "$db" 2>/dev/null)" == "hdb" ]] || out+=("$db")
    done
    echo "${out[@]}"
}

function_all_stop(){
    local sid; sid=$(normalize_target "$1")
    if [[ "$sid" == "ALL" ]]; then
        function_system_stop ALL || { err "Error stopping SAP systems."; return 1; }
        if [[ -n "$(non_hana_dbs)" ]]; then
            function_db_stop ALL || { err "Error stopping databases."; return 1; }
        fi
        return 0
    fi
    if in_list "$sid" $(sap_sids); then
        function_system_stop "$sid" || { err "Error stopping SAP system $sid."; return 1; }
    else
        log "No SAP instances of $sid on this host."
    fi
    if in_list "$sid" $(non_hana_dbs); then
        function_db_stop "$sid" || { err "Error stopping database $sid."; return 1; }
    fi
}

function_all_start(){
    local sid; sid=$(normalize_target "$1")
    if [[ "$sid" == "ALL" ]]; then
        if [[ -n "$(non_hana_dbs)" ]]; then
            function_db_start ALL || { err "Error starting databases."; return 1; }
        fi
        function_system_start ALL || { err "Error starting SAP systems."; return 1; }
        return 0
    fi
    if in_list "$sid" $(non_hana_dbs); then
        function_db_start "$sid" || { err "Error starting database $sid."; return 1; }
    fi
    if in_list "$sid" $(sap_sids); then
        function_system_start "$sid" || { err "Error starting SAP system $sid."; return 1; }
    else
        log "No SAP instances of $sid on this host."
    fi
}

function_all_restart(){
    local sid; sid=$(normalize_target "$1")
    function_all_stop "$sid"  || { err "Error stopping during restart of $sid."; return 1; }
    function_all_start "$sid" || { err "Error starting during restart of $sid."; return 1; }
}

function_all_status(){
    local sid status_rc=0
    sid=$(normalize_target "$1")
    if [[ "$sid" == "ALL" ]] || in_list "$sid" $(sap_sids); then
        function_system_status "$sid" || status_rc=1
    fi
    if [[ "$sid" == "ALL" && -n "$(non_hana_dbs)" ]] || in_list "$sid" $(non_hana_dbs); then
        function_db_status "$sid" || status_rc=1
    fi
    return $status_rc
}

# ---------------------------------------------------------------------------
# Runtime setup
# ---------------------------------------------------------------------------
setup_logging(){
    if [[ -L "$LOG_FILE" ]]; then
        echo "$(date): ! Error: log file $LOG_FILE is a symbolic link. Refusing to write." >&2
        exit 1
    fi
    if [[ -f "$LOG_FILE" ]] && (( $(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0) > LOG_MAX_BYTES )); then
        mv -f "$LOG_FILE" "${LOG_FILE}.1"
    fi
    if ( umask 027; : >> "$LOG_FILE" ) 2>/dev/null; then
        if [[ -n "$C_RESET" ]]; then
            # Colours on the terminal, plain text in the log file
            exec > >(tee >(sed -u 's/\x1b\[[0-9;]*m//g' >> "$LOG_FILE")) 2>&1
        else
            exec > >(tee -a "$LOG_FILE") 2>&1
        fi
    else
        echo "$(date): ! Warning: cannot write to $LOG_FILE, logging only to the terminal." >&2
    fi
}

acquire_lock(){
    command -v flock >/dev/null 2>&1 || { warn "flock not available, no protection against parallel runs."; return 0; }
    if ! { exec 9>>"$LOCK_FILE"; } 2>/dev/null; then
        warn "Cannot open lock file $LOCK_FILE, no protection against parallel runs."
        return 0
    fi
    if ! flock -n 9; then
        err "Another ${SCRIPT_NAME} start/stop is already running (lock $LOCK_FILE)."
        exit 1
    fi
}

# Exits if a SID is not known on this host. $1 = target, $2.. = valid SIDs
require_known_sid(){
    local target=$1; shift
    [[ "$target" == "ALL" ]] && return 0
    in_list "$target" "$@" && return 0
    err "SID '$target' not found on this host. Known: ${*:-none}"
    exit 1
}

require_option(){
    if [[ -z "$1" ]]; then
        err "'option' is required for '$2' command."
        function_display_help
        exit 1
    fi
}

# Checks the status tables printed since the counters were reset.
# $1 = command: *_stop expects everything STOPPED, start/restart expects everything RUNNING.
final_status_check(){
    local expected="RUNNING" bad
    [[ "$1" == *_stop ]] && expected="STOPPED"
    if (( testexec )); then
        log "Final status check skipped (test mode)."
        return 0
    fi
    if [[ "$expected" == "STOPPED" ]]; then bad=$(( STAT_RUNNING + STAT_OTHER )); else bad=$(( STAT_STOPPED + STAT_OTHER )); fi
    if (( bad > 0 )); then
        err "Final status check failed: ${bad} instance(s)/database(s) not ${expected}"
        return 1
    fi
    ok "Final status check: everything ${expected}"
}

# Run header and footer
run_header(){
    echo ""
    echo "${C_BOLD}${RULE}${C_RESET}"
    echo "${C_BOLD} $(function_script_version)  |  ${command}${arg2:+ $arg2}${arg3:+ $arg3}${C_RESET}"
    echo " Host: $(hostname)  |  Started: $(date '+%Y-%m-%d %H:%M:%S %Z')  |  Log: ${LOG_FILE}"
    echo "${C_BOLD}${RULE}${C_RESET}"
}
run_footer(){
    local rc=$1 color="$C_OK" text="Finished successfully"
    (( rc != 0 )) && { color="$C_ERR"; text="Finished with errors"; }
    echo ""
    echo "${color}${RULE}${C_RESET}"
    echo "${color} ${text} (rc=${rc})  |  $(date '+%Y-%m-%d %H:%M:%S %Z')  |  Duration: $(fmt_dur "$SECONDS")${C_RESET}"
    echo "${color}${RULE}${C_RESET}"
    (( testexec )) && test_mode_banner end
}

# Very visible test mode banner. $1 = start|end
test_mode_banner(){
    local line="${C_WARN}##########################################################################${C_RESET}"
    echo "$line"
    if [[ "$1" == "start" ]]; then
        printf "${C_WARN}####  %-64s####${C_RESET}\n" "TEST MODE (--dry-run)" "Commands are only printed: nothing will be stopped or started."
    else
        printf "${C_WARN}####  %-64s####${C_RESET}\n" "END OF TEST MODE RUN" "NOTHING WAS EXECUTED: no instance or database was touched."
    fi
    echo "$line"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if [[ "$1" == "--dry-run" || "$1" == "--test" ]]; then
    testexec=1
    shift
fi

command=$1
arg2=$2
arg3=$3

case "$command" in
    ""|help|-h|--help|-help)
        function_display_help; exit 0 ;;
    version|-v|--version|-version)
        function_script_version; exit 0 ;;
esac

setup_colors
setup_logging

if (( EUID != 0 )); then
    err "This script must be run as root."
    exit 1
fi

SECONDS=0
run_header
(( testexec )) && test_mode_banner start
# Footer (and end of test mode banner) also when the script exits early, e.g. invalid SID
trap 'run_footer $?' EXIT

# 'instance_status detail' is documented as the detailed status
if [[ "$command" == "instance_status" && "${arg2,,}" == "detail" ]]; then
    command="instance_status_det"; arg2="all"
fi

target=$(normalize_target "$arg2")

case "$command" in
    system_stop|system_start|system_restart|db_stop|db_start|db_restart|all_stop|all_start|all_restart|\
    instance_stop|instance_start|instance_restart)
        acquire_lock ;;
esac

function_load_config

rc=0
case "$command" in
    instance_list)
        require_known_sid "$target" $(all_instance_sids)
        function_instance_list "$target"; rc=$? ;;
    instance_status)
        require_known_sid "$target" $(all_instance_sids)
        function_instance_status "$target"; rc=$? ;;
    instance_status_det)
        require_known_sid "$target" $(all_instance_sids)
        function_instance_status_det "$target"; rc=$? ;;
    instance_version)
        require_known_sid "$target" $(all_instance_sids)
        function_instance_version "$target"; rc=$? ;;
    instance_stop|instance_start|instance_restart)
        if [[ -z "$arg2" || -z "$arg3" || "$target" == "ALL" ]]; then
            err "'$command' needs a SID and an instance number, e.g. $command PRD 01"
            exit 1
        fi
        if [[ ! "$arg3" =~ ^[0-9]{1,2}$ ]]; then
            err "Instance number '$arg3' is not valid (00-99)"
            exit 1
        fi
        require_known_sid "$target" $(sap_sids)
        nr=$(printf '%02d' "$((10#$arg3))")
        function_instance_action "${command#instance_}" "$target" "$nr"; rc=$?
        # Final status of the instance (also after an error) and check of the expected state
        if n=$(find_instance "$target" "$nr"); then
            divider "Final status"
            STAT_RUNNING=0; STAT_STOPPED=0; STAT_OTHER=0
            status_block_idx "$n" "Status after ${command} ${target} ${nr}"
            final_status_check "$command" || rc=1
        fi
        ;;
    system_status)
        require_known_sid "$target" $(sap_sids)
        function_system_status "$target"; rc=$? ;;
    system_stop|system_start|system_restart)
        require_option "$arg2" "$command"
        require_known_sid "$target" $(sap_sids)
        "function_${command}" "$target"; rc=$?
        # Final status of the system(s) (also after an error) and check of the expected state
        divider "Final status"
        STAT_RUNNING=0; STAT_STOPPED=0; STAT_OTHER=0
        status_block "$target" 1 "Status after ${command} ${target}"
        final_status_check "$command" || rc=1
        ;;
    db_list)
        function_db_list; rc=$? ;;
    db_status)
        function_db_status "$target"; rc=$? ;;
    db_stop|db_start|db_restart)
        require_option "$arg2" "$command"
        "function_${command}" "$target"; rc=$? ;;
    db_type)
        require_option "$arg2" "$command"
        function_db_type "$arg2"; rc=$? ;;
    all_stop|all_start|all_restart|all_status)
        require_known_sid "$target" $(sap_sids) "${DB_SYSTEMS[@]}"
        "function_${command}" "$target"; rc=$?
        # Final status after a stop/start/restart (also after an error) and check of the expected state
        if [[ "$command" != "all_status" ]]; then
            divider "Final status"
            STAT_RUNNING=0; STAT_STOPPED=0; STAT_OTHER=0
            function_all_status "$target"
            final_status_check "$command" || rc=1
        fi
        ;;
    *)
        err "Unknown command '$command'."
        function_display_help
        rc=1 ;;
esac

exit $rc
