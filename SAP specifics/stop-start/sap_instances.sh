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
declare -r SCRIPT_VERSION="2.1.0"
declare -r SCRIPT_DATE="2026-11-29"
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

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { echo "$(date): $*"; }
warn() { echo "$(date): ! Warning: $*"; }
err()  { echo "$(date): ! Error: $*"; }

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

# Human readable instance label: SID --> PROF_TYPENR_HOST
inst_label(){
    local n=$1
    echo "${I_SID[n]} --> ${I_PROF[n]}_${I_TYPE[n]}${I_NR[n]}_${I_HOST[n]}"
}

function_instance_type(){
    case $1 in
        D)       echo "Dialog (D)" ;;
        DVEBMGS) echo "Dialog Central (DVEBMGS)" ;;
        ASCS)    echo "ABAP Central Services (ASCS)" ;;
        SCS)     echo "JAVA Central Services (SCS)" ;;
        J)       echo "JAVA (J)" ;;
        C)       echo "Content Server" ;;
        SMDA)    echo "Solution Manager Diagnostics (SMDA)" ;;
        HDB)     echo "HANA Database (HDB)" ;;
        *)       echo "Unknown" ;;
    esac
}

# Runs a command as <sid>adm that CHANGES state: printed, skipped in test mode
run_sidadm(){
    local user="${1,,}adm" cmd="$2"
    log "Command: su - ${user} -c \"${cmd}\""
    if (( testexec )); then
        log "[TEST MODE] Not executed"
        return 0
    fi
    su - "$user" -c "$cmd"
}

# Runs a read-only command as <sid>adm (also executed in test mode)
query_sidadm(){
    local user="${1,,}adm" cmd="$2"
    su - "$user" -c "$cmd"
}

# Runs a saphostctrl command that CHANGES state: printed, skipped in test mode
run_hostctrl(){
    log "Command: ${SAPHOSTCTRL} $*"
    if (( testexec )); then
        log "[TEST MODE] Not executed"
        return 0
    fi
    "$SAPHOSTCTRL" "$@"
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
sap_sids(){ systems_with_types D DVEBMGS ASCS SCS J C HDB; }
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
            [[ "${BASH_REMATCH[3]}" != "SMDA" ]] && sap_systems_found=1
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
  system_status [<SID>|all|<empty>]
    Shows the status of the SAP systems (all instances of each SID)
  system_stop <SID|all>
    Stops SAP systems found on the host without the database. HANA instances found in sapservices are
    stopped as part of the system stop. Order: JAVA (J, SCS), ABAP (D, DVEBMGS, ASCS), Content Server, HDB.
  system_start <SID|all>
    Starts SAP systems found on the host without the database. Order: HDB, ABAP (ASCS, DVEBMGS, D after a
    successful R3trans -d), JAVA (SCS, J), Content Server.
  system_restart <SID|all>
    Restarts SAP systems found on the host without the database.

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
  all_status [<SID>|all|<empty>]
    Shows system and database status

Other commands:
  version    Shows the version of this script
  help       Shows this help message

Environment variables: TESTEXEC, SAP_INSTANCES_LOG, SAP_INSTANCES_LOCK, SAPCONTROL_TIMEOUT, SAPCONTROL_DELAY,
  R3TRANS_RETRIES, R3TRANS_WAIT, SAPSTARTSRV_WAIT, HA_ABORT (1 = abort when an instance is HA-controlled)

Examples:
    ${0} instance_list
    ${0} instance_status <SID>
    ${0} --dry-run system_stop all
    ${0} system_restart <SID>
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
    warn "sapstartsrv of $(inst_label "$n") is not reachable. Starting it..."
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
            log "sapstartsrv of $(inst_label "$n") is now available."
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
    for (( k=1; k<=retries; k++ )); do
        log "Attempt $k: Checking DB connectivity for ${sid} using R3trans -d..."
        if query_sidadm "$sid" "R3trans -d"; then
            log "SAP Application can connect to DB. Proceeding with startup."
            DB_CONNECTIVITY_OK[$sid]=1
            return 0
        fi
        if (( testexec )); then
            warn "[TEST MODE] R3trans -d failed for ${sid}. A real start would wait up to $(( R3TRANS_RETRIES * R3TRANS_WAIT ))s and then abort."
            DB_CONNECTIVITY_OK[$sid]=1
            return 0
        fi
        (( k < retries )) && { log "R3trans -d failed. Waiting ${R3TRANS_WAIT}s before retrying..."; sleep "$R3TRANS_WAIT"; }
    done
    err "DB connectivity check failed for ${sid}. Skipping startup."
    return 1
}

function_cleanipc(){
    local sid=$1 nr=$2
    log "Cleaning Shared Memory/semaphores..."
    if ! run_sidadm "$sid" "cleanipc ${nr} remove"; then
        warn "Error cleaning Shared Memory/semaphores for ${sid} instance ${nr}"
    fi
    return 0
}

# Stops or starts instance n
instance_action(){
    local action=$1 n=$2
    local sid="${I_SID[n]}" nr="${I_NR[n]}" type="${I_TYPE[n]}"
    local desc verb fn
    desc=$(function_instance_type "$type")
    if [[ "$action" == "stop" ]]; then
        verb="Stopping"; fn="StopWait ${SAPCONTROL_TIMEOUT} ${SAPCONTROL_DELAY}"
    else
        verb="Starting"; fn="StartWait ${SAPCONTROL_TIMEOUT} ${SAPCONTROL_DELAY}"
    fi
    ensure_sapstartsrv "$n" || return 1
    check_ha "$n" || return 1
    if [[ "$action" == "start" && ( "$type" == "D" || "$type" == "DVEBMGS" ) ]]; then
        log "Checking DB connectivity for ${desc} ==> $(inst_label "$n")"
        check_db_connectivity "$sid" || return 1
    fi
    log "${verb} ${desc} ==> $(inst_label "$n")"
    if ! run_sidadm "$sid" "sapcontrol -nr ${nr} -function ${fn}"; then
        err "${verb} ${desc} failed: $(inst_label "$n")"
        return 1
    fi
    [[ "$action" == "stop" ]] && function_cleanipc "$sid" "$nr"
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
    local n pass
    # Same order as before: regular instances first, then SMDA (DAA) instances
    for pass in main daa; do
        for (( n=0; n<${#I_SID[@]}; n++ )); do
            [[ "$pass" == "main" && "${I_TYPE[n]}" == "SMDA" ]] && continue
            [[ "$pass" == "daa"  && "${I_TYPE[n]}" != "SMDA" ]] && continue
            [[ "$target" == "ALL" || "${I_SID[n]}" == "$target" ]] && log "$(inst_label "$n")"
        done
    done
}

function_instance_status(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_instances_found )); then
        log "No SAP instances found."
        return 0
    fi
    local n rc status_rc=0 found=0
    for (( n=0; n<${#I_SID[@]}; n++ )); do
        [[ "$target" == "ALL" || "${I_SID[n]}" == "$target" ]] || continue
        found=1
        log "Command: su - ${I_SID[n],,}adm -c \"sapcontrol -nr ${I_NR[n]} -function GetProcessList\""
        instance_rc "$n"; rc=$?
        case $rc in
            3)   echo "RUNNING - $(inst_label "$n")" ;;
            4)   echo "STOPPED - $(inst_label "$n")"; status_rc=1 ;;
            0|2) echo "PARTIALLY RUNNING - $(inst_label "$n")"; status_rc=1 ;;
            *)   echo "UNKNOWN (sapstartsrv not reachable, rc=${rc}) - $(inst_label "$n")"; status_rc=1 ;;
        esac
    done
    if (( ! found )); then
        err "Instance SID '${target}' not found"
        return 1
    fi
    return $status_rc
}

function_instance_status_det(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_instances_found )); then
        log "No SAP instances found."
        return 0
    fi
    local n status_rc=0 found=0
    for (( n=0; n<${#I_SID[@]}; n++ )); do
        [[ "$target" == "ALL" || "${I_SID[n]}" == "$target" ]] || continue
        found=1
        echo "$(inst_label "$n")"
        echo "Instance Type: ${I_TYPE[n]} - $(function_instance_type "${I_TYPE[n]}")"
        log "Command: su - ${I_SID[n],,}adm -c \"sapcontrol -nr ${I_NR[n]} -function GetProcessList\""
        query_sidadm "${I_SID[n]}" "sapcontrol -nr ${I_NR[n]} -function GetProcessList"
        (( $? == 3 )) || status_rc=1
        echo "====================================================="
    done
    if (( ! found )); then
        err "Instance SID '${target}' not found"
        return 1
    fi
    return $status_rc
}

function_instance_version(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_instances_found )); then
        log "No SAP instances found."
        return 0
    fi
    local n found=0
    for (( n=0; n<${#I_SID[@]}; n++ )); do
        [[ "$target" == "ALL" || "${I_SID[n]}" == "$target" ]] || continue
        found=1
        echo "$(inst_label "$n")"
        log "Command: su - ${I_SID[n],,}adm -c \"sapcontrol -nr ${I_NR[n]} -function GetVersionInfo\""
        query_sidadm "${I_SID[n]}" "sapcontrol -nr ${I_NR[n]} -function GetVersionInfo"
        echo "=================================="
    done
    if (( ! found )); then
        err "Instance ${target} not found"
        return 1
    fi
}

function_system_status(){
    local target; target=$(normalize_target "$1")
    local sid status_rc=0 sids
    if [[ "$target" == "ALL" ]]; then sids=$(sap_sids); else sids="$target"; fi
    for sid in $sids; do
        log "=== Checking status for SAP system: $sid"
        function_instance_status "$sid" || status_rc=1
    done
    return $status_rc
}

function_system_stop(){
    local target; target=$(normalize_target "$1")
    if (( ! sap_systems_found )); then
        log "No SAP Systems found."
        return 0
    fi
    local sid
    if [[ "$target" == "ALL" ]]; then
        for sid in $(systems_with_types J SCS); do
            log "Processing JAVA system: $sid"
            run_types stop "$sid" J SCS || return 1
        done
        for sid in $(systems_with_types D DVEBMGS ASCS); do
            log "Processing ABAP system: $sid"
            run_types stop "$sid" D DVEBMGS ASCS || return 1
        done
        for sid in $(systems_with_types C); do
            log "Processing Content Server system: $sid"
            run_types stop "$sid" C || return 1
        done
        for sid in $(systems_with_types HDB); do
            log "Processing HDB system: $sid"
            run_types stop "$sid" HDB || return 1
        done
    else
        log "Processing SAP system ==> $target"
        run_types stop "$target" J D DVEBMGS SCS ASCS C HDB || return 1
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
            log "Processing HDB system: $sid"
            run_types start "$sid" HDB || return 1
        done
        for sid in $(systems_with_types D DVEBMGS ASCS); do
            log "Processing ABAP system: $sid"
            run_types start "$sid" ASCS DVEBMGS D || return 1
        done
        for sid in $(systems_with_types J SCS); do
            log "Processing JAVA system: $sid"
            run_types start "$sid" SCS J || return 1
        done
        for sid in $(systems_with_types C); do
            log "Processing Content Server system: $sid"
            run_types start "$sid" C || return 1
        done
    else
        log "Processing SAP system ==> $target"
        run_types start "$target" HDB ASCS SCS C DVEBMGS D J || return 1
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
        log "No database instances found."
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
        log "No database instances found."
        return 0
    fi
    local db
    for db in "${DB_SYSTEMS[@]}"; do
        echo "$db : $(db_type_friendly_name "$(function_db_type "$db")")"
    done
}

# Exit code 1 if the database is not running or the status can not be read
function_db_status(){
    if (( ! db_systems_found )); then
        log "No database instances found."
        return 0
    fi
    local db_name; db_name=$(normalize_target "$1")
    if [[ "$db_name" == "ALL" ]]; then
        local db status_rc=0
        for db in "${DB_SYSTEMS[@]}"; do
            function_db_status "$db" || status_rc=1
        done
        return $status_rc
    fi
    local db_type out rc
    echo "=== Checking status for database: $db_name"
    if ! db_type=$(function_db_type "$db_name"); then
        echo "$db_type"
        err "Unable to determine database type for $db_name"
        return 1
    fi
    log "Command: ${SAPHOSTCTRL} -function GetDatabaseStatus -dbname $db_name -dbtype $db_type"
    out=$("$SAPHOSTCTRL" -function GetDatabaseStatus -dbname "$db_name" -dbtype "$db_type" 2>&1); rc=$?
    log "Database Type: $(db_type_friendly_name "$db_type")"
    echo "$out - $db_name"
    if (( rc != 0 )); then
        err "Error executing GetDatabaseStatus for $db_name (rc=$rc)"
        return 1
    fi
    grep -qiE 'Database Status:[[:space:]]*Running' <<<"$out" || return 1
    return 0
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
    log "${ACTION^} listener '$LISTENER_NAME' for SID '$SID'..."
    local cmd="lsnrctl ${ACTION/check/status} ${LISTENER_NAME}"
    log "Command: su - ${ORA_USER} -c \"${cmd}\""
    if [[ "$ACTION" != "check" ]] && (( testexec )); then
        log "[TEST MODE] Not executed"
        return 0
    fi
    su - "$ORA_USER" -c "$cmd"
}

# db_action <stop|start> <DBNAME> : one database, with -force retry and Oracle listener
db_action(){
    local action=$1 db_name=$2 db_type fn verb
    if [[ "$action" == "stop" ]]; then fn="StopDatabase"; verb="Stopping"; else fn="StartDatabase"; verb="Starting"; fi
    if ! db_type=$(function_db_type "$db_name"); then
        echo "$db_type"
        err "Unable to determine database type for $db_name"
        return 1
    fi
    log "=== ${verb} database $db_name of type $db_type..."
    if run_hostctrl -function "$fn" -dbname "$db_name" -dbtype "$db_type"; then
        log "=== ${verb} database $db_name finished successfully."
    else
        warn "${verb} database $db_name failed. Trying with force option..."
        if run_hostctrl -function "$fn" -dbname "$db_name" -dbtype "$db_type" -force; then
            log "=== ${verb} database $db_name finished successfully with force option."
        else
            err "${verb} database $db_name failed even with force option."
            return 1
        fi
    fi
    # Oracle listeners are not stopped/started by saphostctrl
    if [[ "$db_type" == "ora" ]]; then
        log "=== ${verb} Oracle listener for database $db_name..."
        function_oracle_listener "$db_name" "$action" || warn "Oracle listener ${action} for $db_name returned an error"
    fi
    return 0
}

function_db_stop_start(){
    local action=$1 db_name; db_name=$(normalize_target "$2")
    if (( ! db_systems_found )); then
        log "No database instances found to ${action}."
        return 0
    fi
    if [[ "$db_name" != "ALL" ]]; then
        db_action "$action" "$db_name"
        return $?
    fi
    local db db_type exit_rc=0
    for db in "${DB_SYSTEMS[@]}"; do
        db_type=$(function_db_type "$db" 2>/dev/null)
        if [[ "$db_type" == "hdb" ]]; then
            log "Database $db is a HANA database, it is handled as an SAP instance. Skipping."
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
        log "No database instances found to restart."
        return 0
    fi
    function_db_stop "$1" || return 1
    function_db_start "$1" || return 1
}

# ---------------------------------------------------------------------------
# Combined commands
# ---------------------------------------------------------------------------
function_all_stop(){
    local sid; sid=$(normalize_target "$1")
    if [[ "$sid" == "ALL" ]]; then
        function_system_stop ALL || { err "Error stopping SAP systems."; return 1; }
        function_db_stop ALL     || { err "Error stopping databases."; return 1; }
        return 0
    fi
    if in_list "$sid" $(sap_sids); then
        function_system_stop "$sid" || { err "Error stopping SAP system $sid."; return 1; }
    else
        log "No SAP instances of $sid on this host."
    fi
    if in_list "$sid" "${DB_SYSTEMS[@]}"; then
        function_db_stop "$sid" || { err "Error stopping database $sid."; return 1; }
    else
        log "No database $sid on this host (HANA databases are handled as instances with their own SID)."
    fi
}

function_all_start(){
    local sid; sid=$(normalize_target "$1")
    if [[ "$sid" == "ALL" ]]; then
        function_db_start ALL     || { err "Error starting databases."; return 1; }
        function_system_start ALL || { err "Error starting SAP systems."; return 1; }
        return 0
    fi
    if in_list "$sid" "${DB_SYSTEMS[@]}"; then
        function_db_start "$sid" || { err "Error starting database $sid."; return 1; }
    else
        log "No database $sid on this host (HANA databases are handled as instances with their own SID)."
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
    if [[ "$sid" == "ALL" ]] || in_list "$sid" "${DB_SYSTEMS[@]}"; then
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
        exec > >(tee -a "$LOG_FILE") 2>&1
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

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if [[ "$1" == "--dry-run" || "$1" == "--test" ]]; then
    testexec=1
    shift
fi

command=$1
arg2=$2

case "$command" in
    ""|help|-h|--help|-help)
        function_display_help; exit 0 ;;
    version|-v|--version|-version)
        function_script_version; exit 0 ;;
esac

setup_logging

if (( EUID != 0 )); then
    err "This script must be run as root."
    exit 1
fi

if (( testexec )); then
    log "--> NEW EXECUTION IN TEST MODE !!<--"
else
    log "--> NEW EXECUTION <--"
fi
log "$(function_script_version)"
log "Script called with command: $command and option: $arg2"

# 'instance_status detail' is documented as the detailed status
if [[ "$command" == "instance_status" && "${arg2,,}" == "detail" ]]; then
    command="instance_status_det"; arg2="all"
fi

target=$(normalize_target "$arg2")

case "$command" in
    system_stop|system_start|system_restart|db_stop|db_start|db_restart|all_stop|all_start|all_restart)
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
    system_status)
        require_known_sid "$target" $(sap_sids)
        function_system_status "$target"; rc=$? ;;
    system_stop|system_start|system_restart)
        require_option "$arg2" "$command"
        require_known_sid "$target" $(sap_sids)
        "function_${command}" "$target"; rc=$? ;;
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
        "function_${command}" "$target"; rc=$? ;;
    *)
        err "Unknown command '$command'."
        function_display_help
        rc=1 ;;
esac

if (( rc == 0 )); then log "Finished successfully (rc=0)."; else log "Finished with errors (rc=$rc)."; fi
exit $rc
