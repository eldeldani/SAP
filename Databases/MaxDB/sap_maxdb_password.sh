#!/bin/bash
# Changes the passwords of the MaxDB standard users of an SAP system (CONTROL, SUPERDBA and
# the schema user) and updates the XUSER keys that use them.
# System types: ABAP (schema user SAP<SID>), NetWeaver Java (SAP<SID>DB), Content Server (SAPR3).
# Created by Daniel Munoz
#
# Usage:
#   sap_maxdb_password.sh [--dry-run] --sid <SID> [--users control,superdba,sapsid] [--mode auto|db|xuser]
#                         [--type auto|abap|java|cs]
#
#   --sid      MaxDB database name (for ABAP and Java usually the SAP SID; for Content Server the
#              database SID, e.g. NCQ)
#   --users    users to change (default: control,superdba,sapsid). "sapsid" is the schema user:
#              SAP<SID> (ABAP), SAP<SID>DB (Java) or SAPR3 (Content Server)
#   --type     auto (default): java if /usr/sap/<SID>/J<nr> exists, cs if /usr/sap/<SID>/C<nr>
#              exists or the XUSER key DEFAULT uses SAPR3 without ABAP instances, else abap
#   --mode     auto  (default) db if MaxDB runs on this host (user sqd<sid> exists), else xuser
#              db    change the passwords in the database and update the XUSER keys of this host
#              xuser only update the XUSER keys of this host (application servers on other hosts),
#                    after the change was done on the database host
#   --dry-run  show what would be done, change nothing
#
# XUSER keys: those of <sid>adm and sqd<sid> (whichever exist). dbmcli runs as the first of them
# that has the key c (on a Content Server host usually sqd<sid>).
#
# New passwords come from environment variables (never as arguments):
#   NEW_PW_CONTROL, NEW_PW_SUPERDBA, NEW_PW_SAPSID   for the selected users
#   CUR_PW_SUPERDBA  current SUPERDBA password, only needed to change SAP<SID> without changing
#                    SUPERDBA in the same run and without an XUSER key for SUPERDBA
# Passwords: 8-18 letters and digits, starting with a letter (no special characters, so no
# quoting is needed in dbmcli, SQL, xuser or the shell).
# Lower case letters (SAP Note 2836809): only with MaxDB >= 7.9.10, which stores passwords
# case-sensitive without quotes. Before changing anything the script checks, on the database host,
# that the database is >= 7.9.10 and that DenyAuthentication allows SCRAMSHA256V2 (it never
# changes that parameter). Not checked, to do before (2836809): MaxDB client >= 7.9.10 on all
# application servers and the DB59/LC10/DBACOCKPIT adjustments of SAP Note 2781077.
# Content Server: the SAPR3 password must be upper case letters and digits, because report
# RSCMSPWS cannot set passwords with lower case letters (KBA 3013659).
#
# Steps on the database host (mode db), stopping at the first error:
#   0. Checks: database ONLINE, dbmcli -U c works, backup of every .XUSER.62
#   1. SUPERDBA: dbmcli -U c user_put SUPERDBA PASSWORD=...        (DBM and SQL password)
#   2. SAP<SID>: ALTER PASSWORD SAP<SID> ... in a SUPERDBA SQL session
#   3. CONTROL : dbmcli -U c user_put CONTROL PASSWORD=...
#   After each change, every XUSER key of <sid>adm and sqd<sid> that uses that user is rewritten
#   with the new password, keeping its database, node, SQL mode, timeout and isolation.
#   4. Verification: dbmcli -U c db_state, SUPERDBA and schema user SQL logon, R3trans -d (ABAP)
#   5. Reminder of the manual steps of the system type:
#      Java: new password in the secure store (configtool: jdbc/pool/<SID>/Password, KBA 3081433)
#            and restart of the Java instances
#      Content Server: report RSCMSPWS in every SAP system that uses the repository (SAP Note 661852)
# References: SAP Notes 25591 (DBM/SYSDBA/DBA passwords, checked against version 57), 39439 (XUSER
# entries), 2836809 (case-sensitive passwords, avoided by the password rule) and 2120775 (overview).
# Not done by this script (25591): DB59 secondary connections and logon data saved in Database Studio.
#
# Exit codes: 0 OK, 1 error (see output: which users were already changed), 2 wrong parameters

declare -r SCRIPT_VERSION="1.2.0"
declare -r SCRIPT_DATE="2026-12-29"
# History:
# 1.0.0 - 2026-12-28 - First version (MaxDB 7.9, SAP ABAP).
# 1.1.0 - 2026-12-28 - Passwords with lower case letters (SAP Note 2836809), after checking the
#                      database version (>= 7.9.10) and DenyAuthentication.
# 1.2.0 - 2026-12-29 - NetWeaver Java (SAP<SID>DB) and Content Server (SAPR3), --type option;
#                      XUSER keys may belong to sqd<sid> only (no <sid>adm needed).

# ---------------------------------------------------------------------------
# Output (same layout as sap_instances.sh)
# ---------------------------------------------------------------------------
ts()      { date +%H:%M:%S; }
log()     { echo "$(ts)     $*"; }
section() { echo ""; echo "$(ts) ### $*"; }
step()    { echo "$(ts) >>> $*"; }
cmdline() { echo "             \$ $*"; }
ok()      { echo "$(ts)  OK $*"; }
warn()    { echo "$(ts)  !  Warning: $*"; }
err()     { echo "$(ts)  !! Error: $*"; }
show_output(){ [[ -n "$1" ]] && sed 's/^/             | /' <<<"$1"; return 0; }
declare -r RULE="=========================================================================="

usage(){ sed -n '2,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//'; }

# ---------------------------------------------------------------------------
# Parameters
# ---------------------------------------------------------------------------
testexec=0; SID=""; USERS="control,superdba,sapsid"; MODE="auto"; TYPE="auto"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) testexec=1 ;;
        --sid)     SID="${2^^}"; shift ;;
        --users)   USERS="${2,,}"; shift ;;
        --mode)    MODE="${2,,}"; shift ;;
        --type)    TYPE="${2,,}"; shift ;;
        -h|--help|help) usage; exit 0 ;;
        -v|--version|version) echo "sap_maxdb_password.sh version ${SCRIPT_VERSION} (${SCRIPT_DATE})"; exit 0 ;;
        *) err "Unknown parameter '$1'"; usage; exit 2 ;;
    esac
    shift
done

if (( EUID != 0 )); then err "This script must be run as root."; exit 2; fi
if [[ ! "$SID" =~ ^[A-Z][A-Z0-9]{2}$ ]]; then err "--sid <SID> is required (3 characters)."; exit 2; fi
if [[ ! "$MODE" =~ ^(auto|db|xuser)$ ]]; then err "--mode must be auto, db or xuser."; exit 2; fi
if [[ ! "$TYPE" =~ ^(auto|abap|java|cs)$ ]]; then err "--type must be auto, abap, java or cs."; exit 2; fi

declare -A CHANGE=()
IFS=',' read -r -a _users <<<"$USERS"
for u in "${_users[@]}"; do
    case "$u" in
        control|superdba|sapsid) CHANGE[$u]=1 ;;
        *) err "Unknown user '$u' in --users (control, superdba, sapsid)."; exit 2 ;;
    esac
done

declare -A NEWPW=([control]="$NEW_PW_CONTROL" [superdba]="$NEW_PW_SUPERDBA" [sapsid]="$NEW_PW_SAPSID")
for u in "${!CHANGE[@]}"; do
    pw="${NEWPW[$u]}"
    if [[ -z "$pw" ]]; then err "NEW_PW_${u^^} is not set."; exit 2; fi
    if [[ ! "$pw" =~ ^[A-Za-z][A-Za-z0-9]{7,17}$ ]]; then
        err "NEW_PW_${u^^}: 8-18 letters and digits, starting with a letter (no special characters)."; exit 2
    fi
    [[ "$pw" =~ [a-z] ]] && MIXED_CASE=1
done
MIXED_CASE=${MIXED_CASE:-0}

# Returns 0 if version $1 >= version $2 (e.g. 7.9.10.04 >= 7.9.10)
ver_ge(){ [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }

SIDADM="${SID,,}adm"; SQDSID="sqd${SID,,}"
# OS users whose XUSER keys are updated (the ones that exist)
OS_USERS=()
id "$SIDADM" >/dev/null 2>&1 && OS_USERS+=("$SIDADM")
id "$SQDSID" >/dev/null 2>&1 && OS_USERS+=("$SQDSID")
if (( ${#OS_USERS[@]} == 0 )); then err "Neither $SIDADM nor $SQDSID exists on this host."; exit 2; fi
if [[ "$MODE" == "auto" ]]; then
    if id "$SQDSID" >/dev/null 2>&1; then MODE="db"; else MODE="xuser"; fi
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
TMPFILES=()
cleanup(){ local f; for f in "${TMPFILES[@]}"; do rm -f "$f"; done; }
trap cleanup EXIT

# Runs dbmcli as KEY_OWNER with XUSER key c and the given commands (one per line) from a
# temporary file readable only by KEY_OWNER, so passwords never appear in the process list.
# $1 = text shown instead of the commands (passwords masked), $2 = commands, $3 = extra options
# Prints the dbmcli output; returns 0 only if dbmcli answered OK.
dbmcli_c(){
    local shown=$1 commands=$2 opts=$3 f out rc
    cmdline "dbmcli -U c ${opts:+$opts }-i <file>   # ${shown}"
    f=$(mktemp /tmp/.sap_maxdb_pw.XXXXXX) || return 1
    TMPFILES+=("$f")
    printf '%s\n' "$commands" > "$f"
    chown "$KEY_OWNER" "$f"; chmod 600 "$f"
    out=$(su - "$KEY_OWNER" -c "dbmcli -U c ${opts} -i $f" 2>&1); rc=$?
    rm -f "$f"
    DBMCLI_OUT="$out"
    if (( rc != 0 )) || ! grep -q '^OK' <<<"$out" || grep -q '^ERR' <<<"$out"; then
        show_output "$out"
        return 1
    fi
    return 0
}

# XUSER keys of one OS user: lines "key|user|dbname|node|sqlmode|timeout|isolation"
xuser_keys(){
    su - "$1" -c "xuser list" 2>/dev/null | awk -F: '
        function val(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
        /^Key[ \t]*:/       { if (key != "") print key "|" user "|" db "|" node "|" mode "|" tmo "|" iso
                              key = val(substr($0, index($0, ":") + 1)); user = db = node = mode = tmo = iso = "" }
        /^Username[ \t]*:/  { user = toupper(val(substr($0, index($0, ":") + 1))) }
        /^Dbname[ \t]*:/    { db   = val(substr($0, index($0, ":") + 1)) }
        /^Nodename[ \t]*:/  { node = val(substr($0, index($0, ":") + 1)) }
        /^Sqlmode[ \t]*:/   { mode = val(substr($0, index($0, ":") + 1)) }
        /^Timeout[ \t]*:/   { tmo  = val(substr($0, index($0, ":") + 1)) }
        /^Isolation[ \t]*:/ { iso  = val(substr($0, index($0, ":") + 1)) }
        END { if (key != "") print key "|" user "|" db "|" node "|" mode "|" tmo "|" iso }'
}

# Rewrites every XUSER key (of every OS user) whose user is $1, with password $2
update_xuser(){
    local dbuser=$1 pw=$2 os line key user db node mode tmo iso opts n=0
    for os in "${OS_USERS[@]}"; do
        while IFS='|' read -r key user db node mode tmo iso; do
            [[ -z "$key" || "$user" != "$dbuser" ]] && continue
            opts="-U ${key} -u ${user},<password>"
            [[ -n "$db"   && "$db"   != "<unspecified>" ]] && opts+=" -d ${db}"
            [[ -n "$node" && "$node" != "<unspecified>" ]] && opts+=" -n ${node}"
            [[ -n "$mode" && "$mode" != "<unspecified>" ]] && opts+=" -S ${mode}"
            [[ -n "$tmo"  && "$tmo"  != "<unspecified>" ]] && opts+=" -t ${tmo}"
            [[ -n "$iso"  && "$iso"  != "<unspecified>" ]] && opts+=" -I ${iso}"
            cmdline "su - ${os} -c \"xuser ${opts} set\""
            n=$(( n + 1 ))
            (( testexec )) && continue
            # xuser only takes the password as an argument: it is visible in the process list
            # for the few milliseconds that xuser runs
            if ! su - "$os" -c "xuser ${opts/<password>/$pw} set" >/dev/null 2>&1; then
                err "xuser set failed for key ${key} of ${os}"
                return 1
            fi
        done < <(xuser_keys "$os")
    done
    if (( n == 0 )) && [[ "$TYPE" == "java" && "$dbuser" == "$SAPSID_USER" ]]; then
        log "No XUSER key uses ${dbuser} (normal for Java: AS Java uses the secure store)."
    elif (( n == 0 )); then
        warn "No XUSER key uses ${dbuser} for ${OS_USERS[*]}."
    else
        (( testexec )) || ok "${n} XUSER key(s) updated for ${dbuser}"
    fi
    return 0
}

DONE=()
fail(){
    err "$1"
    if (( ${#DONE[@]} )); then
        err "Already changed in the database: ${DONE[*]}. Their XUSER keys were updated."
        err "Fix the cause and run again only for the remaining users (--users)."
    else
        log "No password was changed."
    fi
    echo ""; echo "$RULE"; echo " Finished with errors (rc=1)"; echo "$RULE"
    exit 1
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
echo ""
echo "$RULE"
echo " sap_maxdb_password.sh version ${SCRIPT_VERSION}  |  SID ${SID}  |  users: ${!CHANGE[*]}  |  mode: ${MODE}"
echo " Host: $(hostname)  |  Started: $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "$RULE"
if (( testexec )); then
    echo "####  TEST MODE (--dry-run): nothing will be changed                    ####"
fi

section "Checks"
# dbmcli runs as the first OS user that has the key c
KEY_OWNER=""
for os in "${OS_USERS[@]}"; do
    while IFS='|' read -r key user db node _; do
        [[ -n "$key" ]] && log "${os} key ${key}: ${user}@${db} (${node})"
        [[ "$key" == "c" && -z "$KEY_OWNER" ]] && KEY_OWNER="$os"
    done < <(xuser_keys "$os")
done
if [[ -z "$KEY_OWNER" ]]; then
    if [[ "$MODE" == "db" ]]; then
        fail "No XUSER key c for ${OS_USERS[*]}: dbmcli -U c cannot log on as CONTROL."
    fi
    KEY_OWNER="${OS_USERS[0]}"
fi
DEFAULT_USER=$(xuser_keys "$KEY_OWNER" | awk -F'|' '$1 == "DEFAULT" { print $2; exit }')

# System type
if [[ "$TYPE" == "auto" ]]; then
    if compgen -G "/usr/sap/${SID}/J[0-9][0-9]" >/dev/null; then TYPE="java"
    elif compgen -G "/usr/sap/${SID}/C[0-9][0-9]" >/dev/null; then TYPE="cs"
    elif [[ "$DEFAULT_USER" == "SAPR3" ]] && ! compgen -G "/usr/sap/${SID}/D*[0-9][0-9]" >/dev/null; then TYPE="cs"
    else TYPE="abap"
    fi
fi
case "$TYPE" in
    abap) TYPE_TEXT="ABAP";                SAPSID_USER="${DEFAULT_USER:-SAP${SID}}" ;;
    java) TYPE_TEXT="NetWeaver Java";      SAPSID_USER="SAP${SID}DB"
          [[ "$DEFAULT_USER" == *DB ]] && SAPSID_USER="$DEFAULT_USER" ;;
    cs)   TYPE_TEXT="SAP Content Server";  SAPSID_USER="${DEFAULT_USER:-SAPR3}" ;;
esac
log "System type: ${TYPE_TEXT}. Schema user: ${SAPSID_USER}. dbmcli runs as ${KEY_OWNER}."
[[ "$TYPE" == "abap" && -z "$DEFAULT_USER" ]] && warn "No XUSER key DEFAULT: assuming schema user ${SAPSID_USER}."

# Content Server: report RSCMSPWS cannot set passwords with lower case letters (KBA 3013659)
if [[ "$TYPE" == "cs" && -n "${CHANGE[sapsid]}" && "${NEWPW[sapsid]}" =~ [a-z] ]]; then
    fail "Content Server: the ${SAPSID_USER} password must have upper case letters and digits only, because report RSCMSPWS cannot set lower case letters (KBA 3013659)."
fi

if [[ "$MODE" == "db" ]]; then
    if ! dbmcli_c "db_state" "db_state"; then
        fail "dbmcli -U c does not work for ${KEY_OWNER} (wrong CONTROL password in key c?)."
    fi
    if ! grep -qi 'ONLINE' <<<"$DBMCLI_OUT"; then
        show_output "$DBMCLI_OUT"
        fail "Database ${SID} is not ONLINE."
    fi
    ok "Database ${SID} is ONLINE, dbmcli -U c works"
    if (( MIXED_CASE )); then
        # SAP Note 2836809: case-sensitive passwords need MaxDB >= 7.9.10 and SCRAMSHA256V2 allowed
        dbmcli_c "dbm_version" "dbm_version" || fail "dbm_version failed."
        dbver=$(awk -F'=' '/^VERSION/ { gsub(/[ \t\r]/, "", $2); print $2; exit }' <<<"$DBMCLI_OUT")
        if [[ -z "$dbver" ]] || ! ver_ge "$dbver" "7.9.10"; then
            fail "The password has lower case letters: needs MaxDB >= 7.9.10 (SAP Note 2836809), this database is ${dbver:-unknown}. Use upper case letters and digits only."
        fi
        if ! dbmcli_c "param_directget DenyAuthentication" "param_directget DenyAuthentication"; then
            fail "Cannot read the database parameter DenyAuthentication (SAP Note 2836809). Use upper case letters and digits only."
        fi
        # Value after the parameter name, whatever the separator (spaces, '=' or ':')
        deny=$(grep -m1 -i 'DenyAuthentication' <<<"$DBMCLI_OUT" | sed -E 's/.*DenyAuthentication//I; s/^[[:space:]=:]+//; s/[[:space:]]+$//; s/[[:space:]]*,[[:space:]]*/,/g')
        if [[ ",${deny^^}," == *",SCRAMSHA256V2,"* ]]; then
            fail "The password has lower case letters, but DenyAuthentication (${deny}) denies SCRAMSHA256V2, the only case-sensitive logon method. Follow SAP Note 2836809 first (client 7.9.10 on all application servers, SAP Note 2781077), or use upper case letters and digits only."
        fi
        ok "Lower case letters allowed: MaxDB ${dbver}, DenyAuthentication=${deny:-<empty>} allows SCRAMSHA256V2"
        warn "Not checked by this script (SAP Note 2836809): MaxDB client >= 7.9.10 on ALL application servers and the DB59/LC10/DBACOCKPIT adjustments of SAP Note 2781077."
    fi
    if [[ -n "${CHANGE[sapsid]}" && -z "${CHANGE[superdba]}" && -z "$CUR_PW_SUPERDBA" ]]; then
        fail "Changing ${SAPSID_USER} needs a SUPERDBA SQL session: set CUR_PW_SUPERDBA or also change superdba."
    fi
fi

if (( ! testexec )); then
    for os in "${OS_USERS[@]}"; do
        home=$(getent passwd "$os" | cut -d: -f6)
        if [[ -f "$home/.XUSER.62" ]]; then
            bak="$home/.XUSER.62.$(date +%Y%m%d%H%M%S).bak"
            cp -p "$home/.XUSER.62" "$bak" || fail "Cannot back up $home/.XUSER.62"
            log "Backup of XUSER keys: $bak"
        fi
    done
fi

if [[ "$MODE" == "xuser" ]] && (( MIXED_CASE )); then
    # The client software of this application server must be >= 7.9.10 (SAP Note 2836809)
    clver=$(su - "$KEY_OWNER" -c "sdbregview -l" 2>/dev/null | awk '/^ *Base / { for (i = 2; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+/) { print $i; exit } }')
    if [[ -z "$clver" ]]; then
        warn "Cannot read the MaxDB client version (sdbregview -l). Case-sensitive passwords need a client >= 7.9.10 (SAP Note 2836809)."
    elif ! ver_ge "$clver" "7.9.10"; then
        fail "The password has lower case letters, but the MaxDB client of this host is ${clver}: it must be >= 7.9.10 (SAP Note 2836809)."
    else
        ok "MaxDB client ${clver} supports case-sensitive passwords"
    fi
fi

if [[ "$MODE" == "xuser" ]]; then
    section "Update XUSER keys (passwords already changed on the database host)"
    for u in superdba sapsid control; do
        [[ -n "${CHANGE[$u]}" ]] || continue
        case $u in superdba) dbu="SUPERDBA" ;; sapsid) dbu="$SAPSID_USER" ;; control) dbu="CONTROL" ;; esac
        step "XUSER keys of ${dbu}"
        update_xuser "$dbu" "${NEWPW[$u]}" || fail "XUSER update for ${dbu} failed."
    done
else
    section "Change passwords in database ${SID}"
    if [[ "$TYPE" == "java" && -n "${CHANGE[sapsid]}" ]]; then
        warn "Java: new database connections of ${SAPSID_USER} fail from now until the secure store has the new password and the Java instances are restarted. Best done with Java stopped."
    fi
    if [[ -n "${CHANGE[superdba]}" ]]; then
        step "SUPERDBA (database system administrator)"
        if (( ! testexec )); then
            dbmcli_c "user_put SUPERDBA PASSWORD=********" "user_put SUPERDBA PASSWORD=${NEWPW[superdba]}" \
                || fail "user_put SUPERDBA failed."
            DONE+=("SUPERDBA")
            ok "Password changed in the database"
        else
            cmdline "dbmcli -U c -i <file>   # user_put SUPERDBA PASSWORD=********"
        fi
        update_xuser "SUPERDBA" "${NEWPW[superdba]}" || fail "XUSER update for SUPERDBA failed."
    fi
    if [[ -n "${CHANGE[sapsid]}" ]]; then
        step "${SAPSID_USER} (SAP schema owner)"
        sysdba_pw="${CUR_PW_SUPERDBA}"
        [[ -n "${CHANGE[superdba]}" ]] && sysdba_pw="${NEWPW[superdba]}"
        if (( ! testexec )); then
            dbmcli_c "sql_connect SUPERDBA,********; sql_execute ALTER PASSWORD ${SAPSID_USER} ********" \
                "sql_connect SUPERDBA,${sysdba_pw}
sql_execute ALTER PASSWORD ${SAPSID_USER} ${NEWPW[sapsid]}" || fail "ALTER PASSWORD ${SAPSID_USER} failed."
            DONE+=("$SAPSID_USER")
            ok "Password changed in the database"
        else
            cmdline "dbmcli -U c -i <file>   # sql_connect SUPERDBA,********; sql_execute ALTER PASSWORD ${SAPSID_USER} ********"
        fi
        update_xuser "$SAPSID_USER" "${NEWPW[sapsid]}" || fail "XUSER update for ${SAPSID_USER} failed."
    fi
    if [[ -n "${CHANGE[control]}" ]]; then
        step "CONTROL (DBM operator)"
        if (( ! testexec )); then
            dbmcli_c "user_put CONTROL PASSWORD=********" "user_put CONTROL PASSWORD=${NEWPW[control]}" \
                || fail "user_put CONTROL failed."
            DONE+=("CONTROL")
            ok "Password changed in the database"
        else
            cmdline "dbmcli -U c -i <file>   # user_put CONTROL PASSWORD=********"
        fi
        # Key c must be updated right away: every later dbmcli -U c uses it
        update_xuser "CONTROL" "${NEWPW[control]}" || fail "XUSER update for CONTROL failed: dbmcli -U c will not work until key c is fixed."
    fi
fi

section "Verification"
if (( testexec )); then
    log "Skipped (test mode)."
else
    vrc=0
    # On application servers dbmcli may not be installed
    if su - "$KEY_OWNER" -c "command -v dbmcli" >/dev/null 2>&1; then
        step "dbmcli -U c db_state"
        if dbmcli_c "db_state" "db_state"; then ok "CONTROL logon with key c works"; else err "dbmcli -U c failed"; vrc=1; fi
    fi
    if [[ "$MODE" == "db" && -n "${CHANGE[superdba]}" ]]; then
        step "SUPERDBA SQL logon"
        if dbmcli_c "sql_connect SUPERDBA,********" "sql_connect SUPERDBA,${NEWPW[superdba]}"; then ok "SUPERDBA logon works"; else err "SUPERDBA logon failed"; vrc=1; fi
    fi
    if [[ "$MODE" == "db" && -n "${CHANGE[sapsid]}" ]]; then
        step "${SAPSID_USER} SQL logon"
        if dbmcli_c "sql_connect ${SAPSID_USER},********" "sql_connect ${SAPSID_USER},${NEWPW[sapsid]}"; then ok "${SAPSID_USER} logon works"; else err "${SAPSID_USER} logon failed"; vrc=1; fi
    fi
    if [[ "$TYPE" == "abap" && -n "${CHANGE[sapsid]}" ]] && id "$SIDADM" >/dev/null 2>&1; then
        step "R3trans -d (SAP work processes connect with key DEFAULT)"
        cmdline "su - ${SIDADM} -c \"R3trans -d\""
        out=$(su - "$SIDADM" -c "cd /tmp && R3trans -d" 2>&1); r=$?
        if (( r == 0 || r == 4 )); then ok "R3trans -d rc=${r}"; else show_output "$out"; err "R3trans -d rc=${r}: the SAP system cannot connect with key DEFAULT"; vrc=1; fi
    fi
    if (( vrc )); then
        echo ""; echo "$RULE"; echo " Finished with errors in the verification (rc=1). Changed: ${DONE[*]:-XUSER keys only}"; echo "$RULE"
        exit 1
    fi
fi

if (( ! testexec )) && [[ "$MODE" == "db" ]]; then
    section "Manual steps still needed"
    log "- Application servers on other hosts: run this script there with --mode xuser (same users)"
    log "- DB59: secondary database connections that use the changed users (SAP Note 25591)"
    log "- Database Studio: logon data saved on the administrators' PCs (SAP Note 25591)"
    if [[ "$TYPE" == "java" && -n "${CHANGE[sapsid]}" ]]; then
        log "- Java secure store: configtool > Secure Store > jdbc/pool/${SID}/Password = new password,"
        log "  Add, Save (KBA 3081433), then restart the Java instances: sap_instances.sh system_restart ${SID}"
    fi
    if [[ "$TYPE" == "cs" && -n "${CHANGE[sapsid]}" ]]; then
        log "- Content Server: report RSCMSPWS in every SAP system that uses the content repositories,"
        log "  with the new ${SAPSID_USER} password (SAP Note 661852); then check the repositories in CSADMIN"
    fi
fi

echo ""
echo "$RULE"
if (( testexec )); then
    echo " END OF TEST MODE RUN: nothing was changed"
else
    echo " Finished successfully (rc=0). Changed: ${DONE[*]:-XUSER keys only}"
fi
echo "$RULE"
exit 0
