#!/usr/bin/env bash
#
# sap_preflight_collect.sh
#
# Run on the Salt master after "state.apply sap_preflight". Collects the JSON
# reports left by the checks on each minion (/var/tmp/sap_preflight/*.json)
# and writes one CSV with all minions, plus a summary per minion.
#
# Usage:
#   ./sap_preflight_collect.sh 'TYSV058*'
#   ./sap_preflight_collect.sh -C 'I@servicenow:nttcms_platform:ASK_AWS_* and G@kernel:Linux'
#   ./sap_preflight_collect.sh -L 'HOST002.domain.net,HOST012.domain.net' -o /tmp/reports
#
# Output: <outdir>/sap_preflight_<timestamp>.csv (separator ";")
#         columns: minion;check;id;status;note;message
#
# Exit codes: 0 = no FAIL, 2 = at least one FAIL or minion without data,
#             3 = usage error.

set -uo pipefail

TARGET_TYPE=""
OUT_DIR="/tmp/sap_preflight_reports"
REMOTE_DIR="/var/tmp/sap_preflight"

usage() {
    cat <<'EOF'
Usage:
  sap_preflight_collect.sh [-C|-L|-G|-N] <target> [-o <output dir>]

  -C   compound target      -L   list of minions
  -G   grain target         -N   nodegroup
  (no flag: glob target, as in "salt '<target>'")
  -o   output directory (default /tmp/sap_preflight_reports)

EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -C|-L|-G|-N) TARGET_TYPE="$1"; shift ;;
        -o) OUT_DIR="${2:-}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "Unknown option: $1" >&2; usage; exit 3 ;;
        *) TARGET="$1"; shift ;;
    esac
done
[[ -n "${TARGET:-}" ]] || { usage; exit 3; }
command -v salt >/dev/null 2>&1 || { echo "salt command not found: run this on the Salt master" >&2; exit 3; }

mkdir -p "$OUT_DIR"
ts=$(date +%Y%m%d_%H%M%S)
raw="$OUT_DIR/sap_preflight_${ts}.json"
csv="$OUT_DIR/sap_preflight_${ts}.csv"

# Each minion returns a JSON list with its reports (sles and/or azure)
remote_cmd="python3 -c 'import json,glob; print(json.dumps([json.load(open(f)) for f in sorted(glob.glob(\"$REMOTE_DIR/*.json\"))]))'"

echo "Collecting reports from target ${TARGET_TYPE:+$TARGET_TYPE }'$TARGET'..."
# shellcheck disable=SC2086
if ! salt $TARGET_TYPE "$TARGET" cmd.run "$remote_cmd" --out=json --static >"$raw" 2>/dev/null; then
    if [[ ! -s "$raw" ]]; then
        echo "No answer from salt for target '$TARGET'" >&2
        exit 2
    fi
fi

python3 - "$raw" "$csv" <<'PY'
import csv, json, sys

raw, out = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(raw))
except ValueError:
    sys.exit("Could not parse the salt output in " + raw)

problems = 0
summary = []
with open(out, "w", newline="") as fh:
    w = csv.writer(fh, delimiter=";")
    w.writerow(["minion", "check", "id", "status", "note", "message"])
    for minion in sorted(data):
        result = data[minion]
        try:
            reports = json.loads(result)
        except (ValueError, TypeError):
            reports = None
        if not reports:
            w.writerow([minion, "", "", "NO DATA", "",
                        "No reports found (state not applied?) " + str(result)[:200]])
            summary.append((minion, "NO DATA", ""))
            problems += 1
            continue
        parts = []
        for r in reports:
            check = r.get("script", "?").replace("sap_preflight_", "").replace(".sh", "")
            for c in r.get("checks", []):
                w.writerow([minion, check, c.get("id", ""), c.get("status", ""),
                            c.get("note", c.get("source", "")), c.get("message", "")])
            fails, warns = r.get("failures", 0), r.get("warnings", 0)
            problems += 1 if fails else 0
            parts.append(f"{check}: {fails} FAIL / {warns} WARN ({r.get('timestamp', '?')})")
        status = "FAIL" if any(r.get("failures", 0) for r in reports) else \
                 "WARN" if any(r.get("warnings", 0) for r in reports) else "OK"
        summary.append((minion, status, ", ".join(parts)))

width = max((len(m) for m, _, _ in summary), default=10)
print()
for minion, status, detail in summary:
    print(f"{minion:<{width}}  {status:<7}  {detail}")
print(f"\nCSV: {out}")
sys.exit(2 if problems else 0)
PY
rc=$?
echo "Raw salt output: $raw"
exit $rc
