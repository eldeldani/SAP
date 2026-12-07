#!/usr/bin/env bash
#
# sap_preflight_sles.sh
#
# Read-only pre-installation check of a SUSE Linux Enterprise Server 15 host
# before installing SAP HANA or an SAP application server (S/4HANA, NetWeaver).
#
# Every check prints the SAP Note it is based on. Notes reviewed for this
# version (PDF exports dated 07.12.2026):
#   2578899 v56 (22.01.2026)  SUSE Linux Enterprise Server 15: Installation Note
#   2684254 v30 (22.07.2026)  SAP HANA DB: Recommended OS settings for SLES 15
#   2235581 v93 (27.10.2026)  SAP HANA: Supported Operating Systems
# Checks that reference other notes (611361, 1597355, 3139184, 1275776) are
# marked "not reviewed" and only raise WARN.
#
# Usage (as root):
#   ./sap_preflight_sles.sh --profile hana
#   ./sap_preflight_sles.sh --profile hana --hana-rev 79.04
#   ./sap_preflight_sles.sh --profile app --json /tmp/preflight_os.json
#
# Exit codes: 0 = all PASS, 1 = at least one WARN, 2 = at least one FAIL,
#             3 = usage error.
#
# The script does not modify the system.

set -uo pipefail

PROFILE=""
JSON_FILE=""
SAPTUNE_SOLUTION=""
HANA_REV=""
FAILURES=0
WARNINGS=0
RESULTS=()          # "STATUS|ID|NOTE|MESSAGE" for the JSON report

# Allows testing on non-SLES machines: PREFLIGHT_OS_RELEASE=/path/to/file
OS_RELEASE_FILE="${PREFLIGHT_OS_RELEASE:-/etc/os-release}"

# ---------------------------------------------------------------------------
# Output helpers (same style as the other scripts in this repository)
# ---------------------------------------------------------------------------
if [[ -t 1 ]] && [[ "${NO_COLOR:-}" != "1" ]]; then
    C_RESET=$'\033[0m'; C_GREEN=$'\033[0;32m'; C_YELLOW=$'\033[1;33m'
    C_BLUE=$'\033[0;34m'; C_RED=$'\033[0;31m'
else
    C_RESET=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_RED=""
fi

usage() {
    cat <<'EOF'
Usage:
  sap_preflight_sles.sh --profile <hana|app> [options]

Options:
  --profile hana|app         hana = SAP HANA database host
                             app  = S/4HANA / NetWeaver application server (ASCS, PAS, AAS)
  --saptune-solution <name>  saptune solution expected. Default: any of
                             hana: HANA, S4HANA-DBSERVER, NETWEAVER+HANA, S4HANA-APP+DB
                             app:  S4HANA-APPSERVER, NETWEAVER, S4HANA-APP+DB, NETWEAVER+HANA
  --hana-rev <rev>           HANA 2.0 revision to be installed (e.g. 59.17, 79.04, 85)
                             to check it against the SLES SP (note 2235581)
  --json <file>              Also write the results as JSON to <file>
  -h, --help                 Display this help text

EOF
}

record() {  # record STATUS ID NOTE MESSAGE
    RESULTS+=("$1|$2|$3|$4")
}
pass() { printf '%sPASS%s  [%s] %s (note %s)\n' "$C_GREEN" "$C_RESET" "$1" "$3" "$2"; record PASS "$1" "$2" "$3"; }
warn() { printf '%sWARN%s  [%s] %s (note %s)\n' "$C_YELLOW" "$C_RESET" "$1" "$3" "$2"; record WARN "$1" "$2" "$3"; WARNINGS=$((WARNINGS + 1)); }
fail() { printf '%sFAIL%s  [%s] %s (note %s)\n' "$C_RED" "$C_RESET" "$1" "$3" "$2"; record FAIL "$1" "$2" "$3"; FAILURES=$((FAILURES + 1)); }
info() { printf '%sINFO%s  [%s] %s\n' "$C_BLUE" "$C_RESET" "$1" "$2"; record INFO "$1" "-" "$2"; }
section() { printf '\n%s== %s ==%s\n' "$C_BLUE" "$*" "$C_RESET"; }

# ver_ge A B -> true if version A >= version B (RPM style VERSION-RELEASE)
ver_ge() {
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$2" ]]
}

# rpm_ver PKG -> prints VERSION-RELEASE or nothing if not installed
rpm_ver() {
    rpm -q --qf '%{VERSION}-%{RELEASE}' "$1" 2>/dev/null | grep -v 'not installed' || true
}

have() { command -v "$1" >/dev/null 2>&1; }

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\t'/ }"; s="${s//$'\n'/ }"
    printf '%s' "$s"
}

write_json() {
    local file="$1" first=1 entry status id note msg
    {
        printf '{\n  "script": "sap_preflight_sles.sh",\n'
        printf '  "host": "%s",\n' "$(json_escape "$(hostname 2>/dev/null)")"
        printf '  "profile": "%s",\n' "$PROFILE"
        printf '  "timestamp": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  "failures": %d,\n  "warnings": %d,\n  "checks": [\n' "$FAILURES" "$WARNINGS"
        for entry in "${RESULTS[@]}"; do
            IFS='|' read -r status id note msg <<<"$entry"
            [[ $first -eq 1 ]] || printf ',\n'
            first=0
            printf '    {"id": "%s", "status": "%s", "note": "%s", "message": "%s"}' \
                "$(json_escape "$id")" "$status" "$(json_escape "$note")" "$(json_escape "$msg")"
        done
        printf '\n  ]\n}\n'
    } >"$file"
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)          PROFILE="${2:-}"; shift 2 ;;
        --saptune-solution) SAPTUNE_SOLUTION="${2:-}"; shift 2 ;;
        --json)             JSON_FILE="${2:-}"; shift 2 ;;
        --hana-rev)         HANA_REV="${2:-}"; shift 2 ;;
        -h|--help)          usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 3 ;;
    esac
done

# Accepted saptune solutions per profile (overridden by --saptune-solution)
case "$PROFILE" in
    hana) SAPTUNE_ACCEPTED="${SAPTUNE_SOLUTION:-HANA S4HANA-DBSERVER NETWEAVER+HANA S4HANA-APP+DB}" ;;
    app)  SAPTUNE_ACCEPTED="${SAPTUNE_SOLUTION:-S4HANA-APPSERVER NETWEAVER S4HANA-APP+DB NETWEAVER+HANA}" ;;
    *) echo "--profile hana|app is required" >&2; usage; exit 3 ;;
esac

if [[ $EUID -ne 0 ]]; then
    echo "WARNING: not running as root; saptune and some checks will be incomplete." >&2
fi

printf 'SAP pre-installation check (SLES 15) - host %s - profile %s - %s\n' \
    "$(hostname 2>/dev/null)" "$PROFILE" "$(date '+%Y-%m-%d %H:%M:%S')"

# ---------------------------------------------------------------------------
# 1. Operating system release
# ---------------------------------------------------------------------------
section "Operating system"

OS_ID=""; OS_VERSION_ID=""; OS_PRETTY=""; OS_VARIANT=""
if [[ -r "$OS_RELEASE_FILE" ]]; then
    OS_ID=$(. "$OS_RELEASE_FILE"; echo "${ID:-}")
    OS_VARIANT=$(. "$OS_RELEASE_FILE"; echo "${VARIANT_ID:-}")
    OS_VERSION_ID=$(. "$OS_RELEASE_FILE"; echo "${VERSION_ID:-}")
    OS_PRETTY=$(. "$OS_RELEASE_FILE"; echo "${PRETTY_NAME:-}")
fi
OS_MAJOR="${OS_VERSION_ID%%.*}"
if [[ "$OS_VERSION_ID" == *.* ]]; then SP="${OS_VERSION_ID#*.}"; else SP=0; fi
[[ "$SP" =~ ^[0-9]+$ ]] || SP=0

if [[ "$OS_MAJOR" != "15" ]] || [[ "$OS_ID" != "sles" && "$OS_ID" != "sles_sap" ]]; then
    fail OS-001 2578899 "Not SLES 15 / SLES for SAP 15 (found: ${OS_PRETTY:-unknown}). This script covers SLES 15 only."
    [[ -n "$JSON_FILE" ]] && write_json "$JSON_FILE"
    exit 2
fi

# SLES for SAP 15 reports ID="sles" + VARIANT_ID="sles-sap"; the base product
# link /etc/products.d/baseproduct -> SLES_SAP.prod confirms it.
base_product=$(basename "$(readlink -f "${PREFLIGHT_PRODUCTS_DIR:-/etc/products.d}/baseproduct" 2>/dev/null)" 2>/dev/null)
if [[ "$OS_ID" == "sles_sap" || "$OS_VARIANT" == "sles-sap" || "$base_product" == "SLES_SAP.prod" ]]; then
    pass OS-001 2578899 "$OS_PRETTY - SLES for SAP Applications (VARIANT_ID=${OS_VARIANT:-n/a}, baseproduct=${base_product:-n/a})"
else
    warn OS-001 2235581 "$OS_PRETTY is plain SLES; SAP strongly recommends SLES for SAP Applications"
fi

if [[ "$PROFILE" == "hana" ]]; then
    # SLES 15 SPs supported for HANA 2.0 and the minimum revision per HANA SPS
    # (note 2235581 v93). Format: "SPS:minimum revision ..."
    case "$SP" in
        7) hana_matrix="05:59.17 07:79.04 08:85" ;;
        6) hana_matrix="05:59.12 07:77 08:80" ;;
        5) hana_matrix="05:59.08 06:67.01 07:70 08:80" ;;
        4) hana_matrix="05:59.02 06:63 07:70" ;;
        3) hana_matrix="05:55 06:60 07:70" ;;
        2) hana_matrix="04:48.01 05:50 06:60" ;;
        1) hana_matrix="04:44 05:50 06:60" ;;
        0) hana_matrix="03:34 04:40 05:50" ;;
        *) hana_matrix="" ;;
    esac
    readable=$(sed -E 's/([0-9]+):([0-9.]+)/SPS\1 >= rev \2/g; s/ SPS/, SPS/g' <<<"$hana_matrix")
    if [[ -z "$hana_matrix" ]]; then
        fail OS-002 2235581 "SLES 15 SP$SP is not listed as supported for SAP HANA 2.0"
    elif [[ -z "$HANA_REV" ]]; then
        pass OS-002 2235581 "SLES 15 SP$SP supported for HANA 2.0: $readable (use --hana-rev to check your revision)"
    elif [[ ! "$HANA_REV" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        warn OS-002 2235581 "--hana-rev '$HANA_REV' not understood (expected e.g. 79.04)"
    else
        rev_major="${HANA_REV%%.*}"
        rev_sps=$(printf '%02d' $((10#$rev_major / 10)))
        min_rev=$(tr ' ' '\n' <<<"$hana_matrix" | awk -F: -v s="$rev_sps" '$1==s {print $2}')
        if [[ -z "$min_rev" ]]; then
            fail OS-002 2235581 "HANA 2.0 SPS$rev_sps (rev $HANA_REV) is not supported on SLES 15 SP$SP. Supported: $readable"
        elif ver_ge "$HANA_REV" "$min_rev"; then
            pass OS-002 2235581 "HANA 2.0 rev $HANA_REV supported on SLES 15 SP$SP (minimum for SPS$rev_sps: $min_rev)"
        else
            fail OS-002 2235581 "HANA 2.0 rev $HANA_REV too old for SLES 15 SP$SP: SPS$rev_sps needs >= rev $min_rev"
        fi
    fi
else
    pass OS-002 2578899 "SLES 15 SP$SP (any SP officially released by SUSE is allowed; latest SP recommended)"
fi

# Running kernel as RPM VERSION-RELEASE (e.g. 6.4.0-150700.53.31.1). uname -r
# omits the last release field (6.4.0-150700.53.31-default), so the RPM owning
# the running kernel image is preferred; uname is the fallback.
UNAME_R=$(uname -r)
KERNEL_FLAVOR="${UNAME_R##*-}"
KERNEL_VER=$(rpm -q --qf '%{VERSION}-%{RELEASE}\n' -f "/boot/vmlinuz-$UNAME_R" 2>/dev/null | grep -v 'not owned' | head -n1)
KERNEL_FROM_UNAME=0
if [[ -z "$KERNEL_VER" ]]; then
    KERNEL_VER="${UNAME_R%-*}"; KERNEL_FROM_UNAME=1
fi

# kernel_ge THRESHOLD -> running kernel >= THRESHOLD (RPM style)
kernel_ge() {
    local thr="$1" kn tn
    if (( KERNEL_FROM_UNAME == 1 )); then
        kn=$(awk -F. '{print NF}' <<<"${KERNEL_VER#*-}")
        tn=$(awk -F. '{print NF}' <<<"${thr#*-}")
        (( tn > kn )) && thr="${thr%.*}"
    fi
    ver_ge "$KERNEL_VER" "$thr"
}

# Registration / support contract (2578899: "Requirements for support")
if have SUSEConnect; then
    reg_status=$(SUSEConnect -s 2>/dev/null || true)
    if grep -q '"status":"Registered"' <<<"$reg_status"; then
        pass OS-003 2578899 "System is registered (updates and support available)"
    elif [[ -z "$reg_status" ]]; then
        warn OS-003 2578899 "Could not read registration status (SUSEConnect -s); on Azure PAYG images check registercloudguest"
    else
        fail OS-003 2578899 "System not (fully) registered: valid support contract and updates are required"
    fi
else
    warn OS-003 2578899 "SUSEConnect not found; cannot check registration"
fi

if have zypper; then
    if timeout 60 zypper --no-refresh -q lr 2>/dev/null | grep -qi 'SAP-Applications'; then
        pass OS-004 2578899 "SAP Applications module repository is configured"
    else
        warn OS-004 2578899 "SAP Applications module repository not found (needed for saptune, sap patterns)"
    fi

    # "strongly recommended to carry out an online update" (2578899)
    timeout 120 zypper --non-interactive --no-refresh patch-check >/dev/null 2>&1
    case $? in
        0)       pass OS-005 2578899 "No pending patches (according to the local repository metadata)" ;;
        100|101) warn OS-005 2578899 "Pending patches (zypper patch-check): bring the system up to date before installing" ;;
        *)       warn OS-005 2578899 "Could not run 'zypper patch-check'" ;;
    esac
fi

if [[ -n "$(rpm_ver patterns-server-enterprise-sap_server)" ]]; then
    pass OS-006 2578899 "Pattern 'SAP Application Server Base' (sap_server) installed"
else
    warn OS-006 2578899 "Pattern 'SAP Application Server Base' (sap_server) not installed (zypper in -t pattern sap_server)"
fi

default_target=$(systemctl get-default 2>/dev/null)
if [[ "$default_target" == "multi-user.target" ]]; then
    pass OS-007 2578899 "Default boot target is non-graphical (multi-user.target)"
else
    warn OS-007 2578899 "Default boot target is '${default_target:-unknown}'; non-graphical multi-user.target recommended"
fi

# ---------------------------------------------------------------------------
# 2. Host name, name resolution and time
# ---------------------------------------------------------------------------
section "Host name, name resolution and time"

short_name=$(hostname 2>/dev/null)
fqdn=$(hostname -f 2>/dev/null || true)
if [[ "$short_name" == *.* ]]; then
    fail OS-010 2578899 "'hostname' returns '$short_name'; it must return only the short host name"
else
    pass OS-010 2578899 "'hostname' returns the short name '$short_name'"
fi
if [[ "$fqdn" == *.* ]]; then
    pass OS-011 2578899 "'hostname -f' returns the FQDN '$fqdn'"
else
    fail OS-011 2578899 "'hostname -f' returns '$fqdn' instead of a fully qualified domain name"
fi
if (( ${#short_name} > 13 )); then
    fail OS-012 "611361 (not reviewed)" "Host name '$short_name' is longer than 13 characters"
else
    pass OS-012 "611361 (not reviewed)" "Host name length ${#short_name} <= 13"
fi
if getent hosts "$fqdn" >/dev/null 2>&1; then
    pass OS-013 2578899 "FQDN resolves to $(getent hosts "$fqdn" | awk '{print $1}' | sort -u | paste -sd, -)"
else
    fail OS-013 2578899 "FQDN '$fqdn' does not resolve (check /etc/hosts and DNS)"
fi

if systemctl is-active --quiet chronyd 2>/dev/null; then
    if have chronyc && chronyc tracking 2>/dev/null | grep -q 'Leap status *: Normal'; then
        pass OS-014 2578899 "chronyd active and synchronised"
    else
        warn OS-014 2578899 "chronyd active but not synchronised (chronyc tracking)"
    fi
else
    fail OS-014 2578899 "chronyd is not active: NTP time synchronisation is required"
fi

# ---------------------------------------------------------------------------
# 3. OS tuning (saptune / sapconf)
# ---------------------------------------------------------------------------
section "OS tuning (saptune)"

saptune_ver=$(rpm_ver saptune)
sapconf_active=0
systemctl is-active --quiet sapconf 2>/dev/null && sapconf_active=1

if [[ -z "$saptune_ver" ]]; then
    if [[ $sapconf_active -eq 1 ]]; then
        warn OS-020 2578899 "sapconf is used instead of saptune; saptune is recommended and required for 'note verify'"
    else
        fail OS-020 2578899 "Neither saptune nor sapconf is installed (OS tuning per note 1275776 is mandatory)"
    fi
else
    if [[ $sapconf_active -eq 1 ]]; then
        fail OS-020 2578899 "saptune $saptune_ver AND sapconf are both active; use only one"
    else
        pass OS-020 2578899 "saptune $saptune_ver installed, sapconf not active"
    fi
    if ver_ge "$saptune_ver" "3.1.3"; then
        pass OS-021 2578899 "saptune >= 3.1.3 (sets kernel.pid_max and starts sysctl-logger)"
    else
        warn OS-021 2578899 "saptune $saptune_ver < 3.1.3; update it"
    fi

    if [[ $EUID -eq 0 ]]; then
        applied=$(saptune solution applied 2>/dev/null || saptune solution enabled 2>/dev/null || true)
        # exact token match ("HANA" must not match "NETWEAVER+HANA")
        SAPTUNE_SOLUTION=""
        for tok in $applied; do
            for acc in $SAPTUNE_ACCEPTED; do
                [[ "$tok" == "$acc" ]] && SAPTUNE_SOLUTION="$tok" && break 2
            done
        done
        if [[ -n "$SAPTUNE_SOLUTION" ]]; then
            if saptune solution verify "$SAPTUNE_SOLUTION" >/tmp/.saptune_verify.$$ 2>&1; then
                pass OS-022 1275776 "saptune solution $SAPTUNE_SOLUTION applied and compliant"
            else
                fail OS-022 1275776 "saptune solution $SAPTUNE_SOLUTION applied but NOT compliant: run 'saptune solution verify $SAPTUNE_SOLUTION'"
            fi
            rm -f /tmp/.saptune_verify.$$
        else
            fail OS-022 1275776 "No suitable saptune solution applied for profile $PROFILE (applied: ${applied:-none}; accepted: ${SAPTUNE_ACCEPTED// /, })"
        fi
        if [[ "$PROFILE" == "hana" ]]; then
            if saptune note verify 2684254 >/dev/null 2>&1; then
                pass OS-023 2684254 "saptune note 2684254 compliant"
            else
                fail OS-023 2684254 "saptune note 2684254 not compliant: run 'saptune note verify 2684254'"
            fi
        fi
    else
        warn OS-022 1275776 "Not root: saptune solution not verified"
    fi
fi

# ---------------------------------------------------------------------------
# 4. Packages, services and known issues from 2578899
# ---------------------------------------------------------------------------
section "Packages and known issues (2578899)"

uuidd_ver=$(rpm_ver uuidd)
if [[ -z "$uuidd_ver" ]]; then
    fail OS-030 2578899 "Package uuidd not installed"
elif ! systemctl is-active --quiet uuidd.socket 2>/dev/null; then
    fail OS-030 2578899 "uuidd.socket is not active (systemctl enable --now uuidd.socket)"
elif [[ "$SP" == "3" ]] && ! ver_ge "$uuidd_ver" "2.36.2-150300.4.17.1"; then
    fail OS-030 2578899 "uuidd $uuidd_ver < 2.36.2-150300.4.17.1 on SP3"
else
    pass OS-030 2578899 "uuidd $uuidd_ver installed, uuidd.socket active"
fi

if [[ -n "$(rpm_ver insserv-compat)" ]]; then
    pass OS-031 2578899 "insserv-compat installed"
else
    fail OS-031 2578899 "insserv-compat missing (HANA / hostagent installation fails without it)"
fi

if [[ -n "$(rpm_ver sysstat)" ]] && systemctl is-enabled --quiet sysstat 2>/dev/null; then
    pass OS-032 2578899 "sysstat installed and enabled"
else
    warn OS-032 2578899 "sysstat not installed/enabled (no sar data collection)"
fi

if (( SP >= 4 )); then
    if systemctl is-active --quiet sysctl-logger 2>/dev/null; then
        pass OS-033 2578899 "sysctl-logger active"
    else
        warn OS-033 2578899 "sysctl-logger not active (recommended from SP4)"
    fi
fi

if [[ -n "$(rpm_ver polkit)" ]]; then
    pass OS-034 "3139184 (not reviewed)" "polkit installed (systemd integration of sapstartsrv / Host Agent)"
else
    fail OS-034 "3139184 (not reviewed)" "polkit missing (required for systemd integration of sapstartsrv)"
fi

pid_max=$(cat /proc/sys/kernel/pid_max 2>/dev/null || echo 0)
if (( pid_max >= 4194304 )); then
    pass OS-035 2578899 "kernel.pid_max = $pid_max"
else
    warn OS-035 2578899 "kernel.pid_max = $pid_max; recommended 4194304"
fi

if [[ "$SP" == "3" || "$SP" == "4" ]] && grep -qw avx2 /proc/cpuinfo 2>/dev/null; then
    glibc_ver=$(rpm_ver glibc)
    if ver_ge "$glibc_ver" "2.31-150300.46.1"; then
        pass OS-036 2578899 "glibc $glibc_ver (AVX2 CPU on SP$SP)"
    else
        fail OS-036 2578899 "glibc $glibc_ver < 2.31-150300.46.1 on AVX2 CPU: HANA may crash"
    fi
fi

if [[ "$SP" == "2" || "$SP" == "3" ]]; then
    psmisc_ver=$(rpm_ver psmisc)
    if [[ -n "$psmisc_ver" ]] && ! ver_ge "$psmisc_ver" "23.0-6.16.1"; then
        fail OS-037 2578899 "psmisc $psmisc_ver can terminate wrong ASCS/ERS processes in clusters: update to >= 23.0-6.16.1"
    else
        pass OS-037 2578899 "psmisc ${psmisc_ver:-not installed}"
    fi
fi

kernel_rel="$KERNEL_VER"
if [[ "$SP" == "2" && "$PROFILE" == "hana" ]]; then
    if kernel_ge "5.3.18-24.24.1"; then
        pass OS-038 2684254 "Kernel $kernel_rel >= 5.3.18-24.24.1"
    else
        fail OS-038 2684254 "Kernel $kernel_rel < 5.3.18-24.24.1 required for HANA on SP2"
    fi
elif [[ "$SP" == "4" && "$PROFILE" == "hana" && "$(uname -m)" == "ppc64le" ]]; then
    if kernel_ge "5.14.21-150400.24.11.1"; then
        pass OS-038 2578899 "Kernel $kernel_rel >= 5.14.21-150400.24.11.1"
    else
        fail OS-038 2578899 "Kernel $kernel_rel: GA SP4 kernel on IBM Power blocks/crashes HANA (__kernel_clock_gettime)"
    fi
fi
info OS-039 "Running kernel $(uname -r); on Azure check kernel flavour requirements in note 3123142 (not reviewed)"

sssd_ver=$(rpm_ver sssd)
if [[ -n "$sssd_ver" ]] && systemctl is-enabled --quiet sssd 2>/dev/null; then
    case "$SP" in
        6) min="2.9.3-150600.3.25.1" ;;
        7) min="2.9.3-150700.9.6.2" ;;
        *) min="" ;;
    esac
    if [[ -n "$min" ]]; then
        if ver_ge "$sssd_ver" "$min"; then
            pass OS-040 2578899 "sssd $sssd_ver >= $min"
        else
            fail OS-040 2578899 "sssd $sssd_ver < $min: pam_limits errors during SAP logon"
        fi
    fi
fi

tcsh_ver=$(rpm_ver tcsh)
if [[ -n "$tcsh_ver" && ( "$SP" == "0" || "$SP" == "1" ) ]]; then
    if ver_ge "$tcsh_ver" "6.20.00-4.9.1"; then
        pass OS-041 2578899 "tcsh $tcsh_ver"
    else
        fail OS-041 2578899 "tcsh $tcsh_ver < 6.20.00-4.9.1 (<sid>adm csh environment fails)"
    fi
fi

if (( SP >= 2 )); then
    bad_mounts=$(awk '$3=="xfs" && $4 ~ /(^|,)(no)?barrier(,|$)/ {print $2}' /proc/mounts /etc/fstab 2>/dev/null | sort -u | paste -sd, -)
    if [[ -n "$bad_mounts" ]]; then
        fail OS-042 2578899 "XFS barrier/nobarrier mount options are no longer supported: $bad_mounts"
    else
        pass OS-042 2578899 "No XFS barrier/nobarrier mount options"
    fi
fi

swap_kb=$(awk '/^SwapTotal/ {print $2}' /proc/meminfo 2>/dev/null)
if [[ "${swap_kb:-0}" -gt 0 ]]; then
    pass OS-043 "1597355 (not reviewed)" "Swap configured: $((swap_kb / 1024)) MiB (check size against the note)"
else
    warn OS-043 "1597355 (not reviewed)" "No swap configured (check recommended size in the note)"
fi

non_none=""
for sched in /sys/block/sd*/queue/scheduler /sys/block/nvme*/queue/scheduler; do
    [[ -r "$sched" ]] || continue
    dev=$(cut -d/ -f4 <<<"$sched")
    active=$(grep -o '\[[^]]*\]' "$sched" | tr -d '[]')
    [[ "$active" != "none" && "$active" != "noop" ]] && non_none+="$dev=$active "
done
if [[ -n "$non_none" ]]; then
    warn OS-044 2578899 "I/O scheduler not 'none' on: ${non_none% } ('none' is usually better; saptune sets it)"
else
    pass OS-044 2578899 "I/O scheduler 'none' on all disks"
fi

# ---------------------------------------------------------------------------
# 5. Profile specific checks
# ---------------------------------------------------------------------------
check_fs() {  # check_fs ID MOUNTPOINT ALLOWED_TYPES_REGEX
    local id="$1" mp="$2" types="$3" fstype
    fstype=$(findmnt -n -o FSTYPE --target "$mp" 2>/dev/null | head -n1)
    if ! findmnt -n "$mp" >/dev/null 2>&1; then
        warn "$id" 2578899 "$mp is not a separate mount point (SAP and database components should be on separate file systems)"
    elif [[ "$fstype" =~ ^($types)$ ]]; then
        pass "$id" 2578899 "$mp mounted ($fstype, $(df -h --output=size "$mp" | tail -n1 | tr -d ' '))"
    else
        fail "$id" 2578899 "$mp has file system type '$fstype' (expected: ${types//|/ or })"
    fi
}

if [[ "$PROFILE" == "hana" ]]; then
    section "SAP HANA OS settings (2684254)"

    numa=$(cat /proc/sys/kernel/numa_balancing 2>/dev/null || echo "n/a")
    if [[ "$numa" == "0" ]]; then
        pass HDB-001 2684254 "Automatic NUMA balancing disabled"
    elif [[ "$numa" == "n/a" ]]; then
        info HDB-001 "kernel.numa_balancing not available (single NUMA node)"
    else
        fail HDB-001 2684254 "Automatic NUMA balancing enabled (kernel.numa_balancing=$numa)"
    fi

    thp=$(grep -o '\[[^]]*\]' /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null | tr -d '[]')
    if (( SP >= 5 )); then expected_thp="madvise"; else expected_thp="never"; fi
    if [[ "$thp" == "$expected_thp" ]]; then
        pass HDB-002 2684254 "Transparent huge pages = $thp (expected for SP$SP)"
    else
        fail HDB-002 2684254 "Transparent huge pages = ${thp:-unknown}, expected $expected_thp for SP$SP"
    fi
    # SUSE TID 000022286 (referenced by 2578899): swap usage / hangs with
    # THP=madvise on multi-NUMA systems, SLES 15 SP5-SP7. Fixed kernels:
    #   SP5 kernel-default-5.14.21-150500.55.136.1
    #   SP6 kernel-default-6.4.0-150600.23.87.1
    #   SP7 kernel-default-6.4.0-150700.53.31.1
    # On a fixed kernel the workaround (defrag=never, khugepaged/defrag=0,
    # saptune note HotFix000022286) must be reverted: defrag=madvise, khugepaged/defrag=1.
    numa_nodes=$(ls -d /sys/devices/system/node/node[0-9]* 2>/dev/null | wc -l)
    case "$SP" in
        5) thp_fix_kernel="5.14.21-150500.55.136.1" ;;
        6) thp_fix_kernel="6.4.0-150600.23.87.1" ;;
        7) thp_fix_kernel="6.4.0-150700.53.31.1" ;;
        *) thp_fix_kernel="" ;;
    esac
    thp_defrag=$(grep -o '\[[^]]*\]' /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null | tr -d '[]')
    khp_defrag=$(cat /sys/kernel/mm/transparent_hugepage/khugepaged/defrag 2>/dev/null)
    if [[ -n "$thp_fix_kernel" && "$thp" == "madvise" ]]; then
        if (( numa_nodes <= 1 )); then
            pass HDB-003 "SUSE TID 22286" "Single NUMA node: not affected by the THP swap/hang issue"
        else
            if [[ "$KERNEL_FLAVOR" != "default" ]]; then
                warn HDB-003 "SUSE TID 22286" "Kernel flavour '$KERNEL_FLAVOR': fixed versions are only published for kernel-default, verify manually"
            fi
            workaround=0
            [[ "$thp_defrag" == "never" || "$khp_defrag" == "0" ]] && workaround=1
            if kernel_ge "$thp_fix_kernel"; then
                if (( workaround == 1 )); then
                    warn HDB-003 "SUSE TID 22286" "Kernel $KERNEL_VER is fixed but the workaround is still active (defrag=$thp_defrag, khugepaged/defrag=$khp_defrag): revert it (saptune note revert HotFix000022286 if saptune < 3.2.3)"
                else
                    pass HDB-003 "SUSE TID 22286" "Kernel $KERNEL_VER >= $thp_fix_kernel (THP fix), defrag=$thp_defrag, khugepaged/defrag=$khp_defrag"
                fi
            else
                if (( workaround == 1 )); then
                    warn HDB-003 "SUSE TID 22286" "Kernel $KERNEL_VER < $thp_fix_kernel with $numa_nodes NUMA nodes; THP defrag workaround active. Install the fixed kernel and revert the workaround"
                else
                    fail HDB-003 "SUSE TID 22286" "Kernel $KERNEL_VER < $thp_fix_kernel with $numa_nodes NUMA nodes and THP=madvise: risk of swap/hangs. Install the fixed kernel"
                fi
            fi
        fi
    fi

    ksm=$(cat /sys/kernel/mm/ksm/run 2>/dev/null || echo 0)
    if [[ "$ksm" == "0" ]]; then
        pass HDB-004 2684254 "Kernel samepage merging (KSM) disabled"
    else
        fail HDB-004 2684254 "KSM enabled (/sys/kernel/mm/ksm/run=$ksm)"
    fi

    if [[ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]]; then
        gov=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)
        if [[ "$gov" == "performance" ]]; then
            pass HDB-005 2684254 "CPU frequency governor = performance"
        else
            fail HDB-005 2684254 "CPU frequency governor = $gov (expected performance)"
        fi
    else
        info HDB-005 "CPU frequency scaling / C-states not exposed to the guest (normal on Azure VMs)"
    fi

    # TSX (Intel only): default "off" on SP6 from kernel 6.4.0-150600.23.42.1 and on
    # SP7, changed to "auto" with 6.4.0-150600.23.65.1 (SP6) / 6.4.0-150700.53.11.1 (SP7)
    if grep -q GenuineIntel /proc/cpuinfo 2>/dev/null && (( SP >= 6 )); then
        case "$SP" in
            6) tsx_auto_kernel="6.4.0-150600.23.65.1" ;;
            *) tsx_auto_kernel="6.4.0-150700.53.11.1" ;;
        esac
        if grep -qw rtm /proc/cpuinfo; then
            pass HDB-006 2684254 "Intel TSX enabled"
        elif grep -Eq 'tsx=(on|auto)' /proc/cmdline; then
            info HDB-006 "tsx= set on the kernel command line but TSX not visible: CPU affected by TAA or not exposed by the hypervisor"
        elif ! kernel_ge "$tsx_auto_kernel"; then
            warn HDB-006 2684254 "Intel TSX off by default in kernel $kernel_rel: update to >= $tsx_auto_kernel or add kernel parameter tsx=auto"
        else
            info HDB-006 "Kernel defaults to tsx=auto but TSX not visible: CPU affected by TAA or not exposed by the hypervisor"
        fi
    fi

    section "SAP HANA file systems"
    check_fs HDB-010 /hana/data   'xfs|nfs|nfs4'
    check_fs HDB-011 /hana/log    'xfs|nfs|nfs4'
    check_fs HDB-012 /hana/shared 'xfs|nfs|nfs4'
    check_fs HDB-013 /usr/sap     'xfs|ext4|nfs|nfs4'
else
    section "Application server file systems"
    check_fs APP-001 /usr/sap 'xfs|ext4|nfs|nfs4'
    check_fs APP-002 /sapmnt  'xfs|ext4|nfs|nfs4'
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
section "Summary"
printf 'Failures: %d   Warnings: %d\n' "$FAILURES" "$WARNINGS"
if [[ -n "$JSON_FILE" ]]; then
    write_json "$JSON_FILE" && echo "JSON report written to $JSON_FILE"
fi

if (( FAILURES > 0 )); then exit 2; elif (( WARNINGS > 0 )); then exit 1; else exit 0; fi
