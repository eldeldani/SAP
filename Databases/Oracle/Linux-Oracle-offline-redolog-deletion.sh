#!/bin/bash
#
# Watches /oracle/<SID>/oraarch in a loop. Every <interval_seconds> it checks
# the filesystem usage; if it is above <threshold_percentage>, it deletes the
# offline redo log files (*.dbf) older than 60 minutes.
# Everything it does is written to a log file (and to stdout).
#
# Usage:
#   Linux-Oracle-offline-redolog-deletion.sh <SID> <threshold_percentage> [interval_seconds] [log_file]
#
#   interval_seconds  default: 300
#   log_file          default: /oracle/<SID>/saparch/offline_redolog_deletion_<SID>.log
#                     (falls back to /tmp/offline_redolog_deletion_<SID>.log if not writable)
#
# Example (in background, survives logout):
#   nohup ./Linux-Oracle-offline-redolog-deletion.sh PRD 85 300 >/dev/null 2>&1 &
#
# Stop it with: kill <PID>   (the PID is written in the log at start-up)
#
# WARNING: files deleted here may not have been saved by brarchive yet.
# That leaves a gap in the redo log chain: run a full brbackup afterwards.

# This script checks the usage of the filesystem where Oracle redo logs are stored and deletes .dbf files older than 60 minutes if the usage exceeds a specified threshold.
# Usage: ./Linux-Oracle-offline-redolog-deletion.sh <SID> <threshold_percentage>
# Example: ./Linux-Oracle-offline-redolog-deletion.sh ORCL 80
# The script takes two arguments: the Oracle SID and the threshold percentage. 
# It checks if the filesystem usage exceeds the threshold and deletes .dbf files older than 60 minutes 
# if necessary.

PATH='/usr/sbin:/usr/bin:/sbin:/bin'
export PATH
LC_ALL=C
export LC_ALL

SID=${1:-}
THRESHOLD=${2:-}
INTERVAL=${3:-300}
LOGFILE=${4:-}

MIN_AGE_MINUTES=60

ts() { date '+%F %T'; }

# Before the log file is set up, messages go to stderr only.
die() {
    echo "$(ts): ERROR: $*" >&2
    exit 2
}

if [ -z "$SID" ] || [ -z "$THRESHOLD" ]; then
    die "Usage: $0 <SID> <threshold_percentage> [interval_seconds] [log_file]"
fi

case "$SID" in
    [[:alnum:]][[:alnum:]][[:alnum:]]) ;;
    *) die "Invalid SID: $SID" ;;
esac

case "$THRESHOLD" in
    ''|*[!0-9]*) die "Threshold must be a numeric percentage." ;;
esac

if [ "$THRESHOLD" -lt 1 ] || [ "$THRESHOLD" -gt 100 ]; then
    die "Threshold must be between 1 and 100."
fi

case "$INTERVAL" in
    ''|*[!0-9]*) die "Interval must be a number of seconds." ;;
esac

if [ "$INTERVAL" -lt 10 ]; then
    die "Interval must be at least 10 seconds."
fi

FILESYSTEM="/oracle/${SID}/oraarch"

if [ ! -d "$FILESYSTEM" ]; then
    die "Directory does not exist: $FILESYSTEM"
fi

# Log file: argument, else saparch, else /tmp.
if [ -z "$LOGFILE" ]; then
    LOGFILE="/oracle/${SID}/saparch/offline_redolog_deletion_${SID}.log"
    if ! touch "$LOGFILE" 2>/dev/null; then
        LOGFILE="/tmp/offline_redolog_deletion_${SID}.log"
    fi
fi

if ! touch "$LOGFILE" 2>/dev/null; then
    die "Cannot write log file: $LOGFILE"
fi

log() {
    echo "$(ts): $*" | tee -a "$LOGFILE"
}

log_error() {
    echo "$(ts): ERROR: $*" | tee -a "$LOGFILE" >&2
}

# Only one instance per SID.
LOCKFILE="/tmp/offline_redolog_deletion_${SID}.lock"
exec 9>"$LOCKFILE" || die "Cannot open lock file: $LOCKFILE"
if ! flock -n 9; then
    die "Another instance is already running for SID $SID (lock: $LOCKFILE)"
fi

RUNNING=1
trap 'log "Signal received; stopping."; RUNNING=0' INT TERM
trap 'log "Stopped (PID $$)."' EXIT

get_usage() {
    # -P gives a predictable one-line-per-filesystem output format.
    df -P -k "$FILESYSTEM" 2>/dev/null |
        awk 'NR == 2 { gsub(/%/, "", $5); print $5 }'
}

log "Started (PID $$): SID=$SID THRESHOLD=${THRESHOLD}% INTERVAL=${INTERVAL}s FILESYSTEM=$FILESYSTEM MIN_AGE=${MIN_AGE_MINUTES}min LOGFILE=$LOGFILE"

while [ "$RUNNING" -eq 1 ]; do
    USAGE=$(get_usage)

    case "$USAGE" in
        ''|*[!0-9]*)
            log_error "Could not determine filesystem usage for $FILESYSTEM"
            ;;
        *)
            if [ "$USAGE" -gt "$THRESHOLD" ]; then
                log "USAGE=${USAGE}% > ${THRESHOLD}%: deleting .dbf files older than ${MIN_AGE_MINUTES} minutes."

                # -print before -delete: each file is logged as it is deleted,
                # so the log shows exactly what was removed.
                COUNT=0
                while IFS= read -r f; do
                    log "Deleted: $f"
                    COUNT=$((COUNT + 1))
                done < <(find "$FILESYSTEM" -type f -name '*.dbf' -mmin +"$MIN_AGE_MINUTES" -print -delete 2>>"$LOGFILE")

                # Exit status of the find in the process substitution.
                wait $! 2>/dev/null
                rc=$?
                if [ "$rc" -ne 0 ] && [ "$rc" -ne 127 ]; then
                    log_error "find/delete returned rc=$rc (see messages above)"
                fi

                if [ "$COUNT" -eq 0 ]; then
                    log "No .dbf files older than ${MIN_AGE_MINUTES} minutes to delete."
                else
                    log "$COUNT file(s) deleted. USAGE now: $(get_usage)%"
                fi
            else
                log "USAGE=${USAGE}% <= ${THRESHOLD}%: nothing to do."
            fi
            ;;
    esac

    # sleep in the background so a kill/Ctrl-C stops the script right away.
    [ "$RUNNING" -eq 1 ] || break
    sleep "$INTERVAL" &
    wait $!
done
