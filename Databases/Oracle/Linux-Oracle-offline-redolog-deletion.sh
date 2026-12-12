#!/bin/bash
#
# Watches /oracle/<SID>/oraarch in a loop. Every <interval_seconds> it checks
# the filesystem usage; if it is at or above <threshold_percentage>, it deletes
# the oldest offline redo log files (*.dbf) one by one, until usage is just
# below the threshold. Files newer than 60 minutes are never deleted.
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
            if [ "$USAGE" -ge "$THRESHOLD" ]; then
                log "USAGE=${USAGE}% >= ${THRESHOLD}%: deleting oldest .dbf files (older than ${MIN_AGE_MINUTES} min) until usage < ${THRESHOLD}%."

                # Candidates sorted by modification time, oldest first.
                # Delete one at a time and re-check usage after each one.
                COUNT=0
                while IFS= read -r f; do
                    [ "$RUNNING" -eq 1 ] || break
                    if rm -f -- "$f" 2>>"$LOGFILE"; then
                        COUNT=$((COUNT + 1))
                        USAGE=$(get_usage)
                        log "Deleted: $f (USAGE now ${USAGE}%)"
                    else
                        log_error "Could not delete: $f"
                    fi
                    case "$USAGE" in
                        ''|*[!0-9]*)
                            log_error "Could not determine filesystem usage; stopping deletion for this cycle."
                            break
                            ;;
                    esac
                    [ "$USAGE" -lt "$THRESHOLD" ] && break
                done < <(find "$FILESYSTEM" -type f -name '*.dbf' -mmin +"$MIN_AGE_MINUTES" -printf '%T@ %p\n' 2>>"$LOGFILE" |
                         sort -n | cut -d' ' -f2-)

                if [ "$COUNT" -eq 0 ]; then
                    log "WARNING: No .dbf files older than ${MIN_AGE_MINUTES} minutes to delete; usage still ${USAGE}%."
                elif [ "$USAGE" -lt "$THRESHOLD" ] 2>/dev/null; then
                    log "$COUNT file(s) deleted. USAGE now ${USAGE}% < ${THRESHOLD}%."
                else
                    log "WARNING: $COUNT file(s) deleted but USAGE is still ${USAGE}% (no more files older than ${MIN_AGE_MINUTES} min)."
                fi
            else
                log "USAGE=${USAGE}% < ${THRESHOLD}%: nothing to do."
            fi
            ;;
    esac

    # sleep in the background so a kill/Ctrl-C stops the script right away.
    [ "$RUNNING" -eq 1 ] || break
    sleep "$INTERVAL" &
    wait $!
done
