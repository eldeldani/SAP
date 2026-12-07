#!/usr/bin/env bash
#
# sap_preflight_azure.sh
#
# Read-only check, run INSIDE an Azure VM, of the Azure prerequisites for SAP
# before installing SAP HANA or an SAP application server.
#
# Data sources:
#   - Azure Instance Metadata Service (IMDS) - no login needed
#   - Local state of the VM (network VF devices, waagent extensions)
#   - Optional (--with-az): Azure CLI, if installed and logged in, to confirm
#     NIC and extension settings from the Azure Resource Manager side
#
# Notes reviewed for this version (PDF exports dated 07.12.2026):
#   1928533 v204 (03.12.2026)  SAP Applications on Microsoft Azure: Supported
#                              Products and Azure VM types
#   2191498 v5   (21.03.2022)  SAP on Linux with Azure: Enhanced Monitoring
# Checks based on Microsoft documentation or on notes not reviewed (2015553,
# 3123142) are marked accordingly.
#
# Usage:
#   ./sap_preflight_azure.sh --profile hana
#   ./sap_preflight_azure.sh --profile app --with-az --json /tmp/preflight_azure.json
#
# Exit codes: 0 = all PASS, 1 = at least one WARN, 2 = at least one FAIL,
#             3 = usage error.
#
# The script does not modify the VM or any Azure resource.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROFILE=""
JSON_FILE=""
WITH_AZ=0
HANA_WORKLOAD=""
VM_LIST=""            # path or URL; empty = download from LISTS_URL, fall back to local copy
HANA_LIST=""
OFFLINE=0
# Where the VM lists are downloaded from (raw files of the GitHub repository).
# Override with PREFLIGHT_LISTS_URL to use an internal mirror.
LISTS_URL="${PREFLIGHT_LISTS_URL:-https://raw.githubusercontent.com/eldeldani/SAP/main/SAP%20specifics/SAP%20in%20Azure}"
TMP_DIR=""
FAILURES=0
WARNINGS=0
RESULTS=()

IMDS_URL="http://169.254.169.254/metadata/instance?api-version=2021-02-01"
OS_RELEASE_FILE="${PREFLIGHT_OS_RELEASE:-/etc/os-release}"
# Testing on a non-Azure machine: PREFLIGHT_IMDS_FILE=/path/to/imds.json
IMDS_FILE="${PREFLIGHT_IMDS_FILE:-}"

if [[ -t 1 ]] && [[ "${NO_COLOR:-}" != "1" ]]; then
    C_RESET=$'\033[0m'; C_GREEN=$'\033[0;32m'; C_YELLOW=$'\033[1;33m'
    C_BLUE=$'\033[0;34m'; C_RED=$'\033[0;31m'
else
    C_RESET=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_RED=""
fi

usage() {
    cat <<'EOF'
Usage:
  sap_preflight_azure.sh --profile <hana|app> [options]

Options:
  --profile hana|app     hana = SAP HANA database VM
                         app  = S/4HANA / NetWeaver application server VM
  --with-az              Also query Azure Resource Manager with the Azure CLI
                         (az must be installed and logged in, e.g. az login --identity)
  --vm-list <file|URL>   VM types list (default: download azure_sap_supported_vm_types.txt
                         from the repository, local copy next to the script as fallback)
  --hana-list <file|URL> HANA certified VM types (default: same for
                         azure_hana_certified_vm_types.txt)
  --offline              Do not download the lists; use only local files
  --hana-workload <w>    Workload the HANA VM must be certified for:
                         oltp | oltp-scaleout | olap | olap-scaleout | b1
  --json <file>          Also write the results as JSON to <file>
  -h, --help             Display this help text

EOF
}

record() { RESULTS+=("$1|$2|$3|$4"); }
pass() { printf '%sPASS%s  [%s] %s (%s)\n' "$C_GREEN" "$C_RESET" "$1" "$3" "$2"; record PASS "$1" "$2" "$3"; }
warn() { printf '%sWARN%s  [%s] %s (%s)\n' "$C_YELLOW" "$C_RESET" "$1" "$3" "$2"; record WARN "$1" "$2" "$3"; WARNINGS=$((WARNINGS + 1)); }
fail() { printf '%sFAIL%s  [%s] %s (%s)\n' "$C_RED" "$C_RESET" "$1" "$3" "$2"; record FAIL "$1" "$2" "$3"; FAILURES=$((FAILURES + 1)); }
info() { printf '%sINFO%s  [%s] %s\n' "$C_BLUE" "$C_RESET" "$1" "$2"; record INFO "$1" "-" "$2"; }
section() { printf '\n%s== %s ==%s\n' "$C_BLUE" "$*" "$C_RESET"; }
have() { command -v "$1" >/dev/null 2>&1; }

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\t'/ }"; s="${s//$'\n'/ }"
    printf '%s' "$s"
}

write_json() {
    local file="$1" first=1 entry status id note msg
    {
        printf '{\n  "script": "sap_preflight_azure.sh",\n'
        printf '  "host": "%s",\n' "$(json_escape "$(hostname 2>/dev/null)")"
        printf '  "profile": "%s",\n' "$PROFILE"
        printf '  "vm_size": "%s",\n' "$(json_escape "${VM_SIZE:-}")"
        printf '  "timestamp": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '  "failures": %d,\n  "warnings": %d,\n  "checks": [\n' "$FAILURES" "$WARNINGS"
        for entry in "${RESULTS[@]}"; do
            IFS='|' read -r status id note msg <<<"$entry"
            [[ $first -eq 1 ]] || printf ',\n'
            first=0
            printf '    {"id": "%s", "status": "%s", "source": "%s", "message": "%s"}' \
                "$(json_escape "$id")" "$status" "$(json_escape "$note")" "$(json_escape "$msg")"
        done
        printf '\n  ]\n}\n'
    } >"$file"
}

finish() {
    section "Summary"
    printf 'Failures: %d   Warnings: %d\n' "$FAILURES" "$WARNINGS"
    if [[ -n "$JSON_FILE" ]]; then
        write_json "$JSON_FILE" && echo "JSON report written to $JSON_FILE"
    fi
    if (( FAILURES > 0 )); then exit 2; elif (( WARNINGS > 0 )); then exit 1; else exit 0; fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --profile)   PROFILE="${2:-}"; shift 2 ;;
        --with-az)   WITH_AZ=1; shift ;;
        --vm-list)   VM_LIST="${2:-}"; shift 2 ;;
        --hana-list) HANA_LIST="${2:-}"; shift 2 ;;
        --offline)   OFFLINE=1; shift ;;
        --hana-workload) HANA_WORKLOAD="${2:-}"; shift 2 ;;
        --json)      JSON_FILE="${2:-}"; shift 2 ;;
        -h|--help)   usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 3 ;;
    esac
done
[[ "$PROFILE" == "hana" || "$PROFILE" == "app" ]] || { echo "--profile hana|app is required" >&2; usage; exit 3; }
case "$HANA_WORKLOAD" in
    ""|oltp|oltp-scaleout|olap|olap-scaleout|b1) ;;
    *) echo "--hana-workload must be oltp, oltp-scaleout, olap, olap-scaleout or b1" >&2; exit 3 ;;
esac
have python3 || { echo "python3 is required (part of the SLES 15 base system)" >&2; exit 3; }

printf 'SAP pre-installation check (Azure) - host %s - profile %s - %s\n' \
    "$(hostname 2>/dev/null)" "$PROFILE" "$(date '+%Y-%m-%d %H:%M:%S')"

# ---------------------------------------------------------------------------
# 0. VM lists: download the current version from the repository so they do
#    not have to be copied next to the script; local copy as fallback.
# ---------------------------------------------------------------------------
TMP_DIR=$(mktemp -d /tmp/sap_preflight_azure.XXXXXX)
trap 'rm -rf "$TMP_DIR"' EXIT

fetch_list() {  # fetch_list <option value> <default file name> -> prints local path, source on fd 3
    local value="$1" name="$2" url="" dest
    dest="$TMP_DIR/$name"
    if [[ -n "$value" && ! "$value" =~ ^https?:// ]]; then
        echo "$value"; echo "file $value" >&3; return
    fi
    if [[ "$value" =~ ^https?:// ]]; then url="$value"
    elif (( OFFLINE == 0 )); then url="$LISTS_URL/$name"; fi
    if [[ -n "$url" ]] && curl -fsSL --max-time 20 -o "$dest" "$url" 2>/dev/null \
       && grep -qE '^Standard_' "$dest"; then
        echo "$dest"; echo "download $url" >&3; return
    fi
    if [[ -r "$SCRIPT_DIR/$name" ]]; then
        echo "$SCRIPT_DIR/$name"
        if [[ -n "$url" ]]; then echo "fallback $SCRIPT_DIR/$name (download failed: $url)" >&3
        else echo "file $SCRIPT_DIR/$name" >&3; fi
        return
    fi
    echo "$SCRIPT_DIR/$name"; echo "missing ${url:-$SCRIPT_DIR/$name}" >&3
}

section "VM lists"
for spec in "VM_LIST azure_sap_supported_vm_types.txt" "HANA_LIST azure_hana_certified_vm_types.txt"; do
    read -r var name <<<"$spec"
    exec 3>"$TMP_DIR/.src"
    path=$(fetch_list "${!var}" "$name")
    exec 3>&-
    read -r src_kind src_detail <"$TMP_DIR/.src"
    printf -v "$var" '%s' "$path"
    list_version=$(grep -m1 -oE '(Version [0-9]+, released [0-9.]+|export of [0-9.]+)' "$path" 2>/dev/null)
    case "$src_kind" in
        download) info AZ-000 "$name downloaded from repository${list_version:+ ($list_version)}" ;;
        file)     info AZ-000 "$name read from $src_detail${list_version:+ ($list_version)}" ;;
        fallback) warn AZ-000 "Lists" "Could not download $name; using local copy $src_detail${list_version:+ ($list_version)}" ;;
        missing)  warn AZ-000 "Lists" "$name not available (download failed and no local copy): $src_detail" ;;
    esac
done

# ---------------------------------------------------------------------------
# 1. Instance metadata (IMDS)
# ---------------------------------------------------------------------------
section "Azure instance metadata"

if [[ -n "$IMDS_FILE" ]]; then
    IMDS_JSON=$(cat "$IMDS_FILE")
else
    IMDS_JSON=$(curl -s --max-time 5 --noproxy '*' -H 'Metadata:true' "$IMDS_URL" 2>/dev/null || true)
fi
if [[ -z "$IMDS_JSON" ]] || ! python3 -c 'import json,sys; json.loads(sys.argv[1])' "$IMDS_JSON" 2>/dev/null; then
    fail AZ-001 "Azure IMDS" "Azure Instance Metadata Service not reachable: is this an Azure VM? (check proxy settings for 169.254.169.254)"
    finish
fi

# Flatten the fields we need into shell variables + one line per disk
IMDS_PARSED=$(python3 - "$IMDS_JSON" <<'PY'
import json, sys, shlex
d = json.loads(sys.argv[1]); c = d.get("compute", {})
def out(k, v): print(f"{k}={shlex.quote(str(v if v is not None else ''))}")
out("VM_SIZE", c.get("vmSize")); out("VM_NAME", c.get("name"))
out("VM_LOCATION", c.get("location")); out("VM_ZONE", c.get("zone"))
out("VM_RG", c.get("resourceGroupName")); out("VM_SUB", c.get("subscriptionId"))
out("VM_RESOURCE_ID", c.get("resourceId"))
out("VM_PPG", c.get("placementGroupId"))
ir = c.get("storageProfile", {}).get("imageReference", {}) or {}
out("IMG", f"{ir.get('publisher','')}:{ir.get('offer','')}:{ir.get('sku','')}:{ir.get('version','')}")
sp = c.get("storageProfile", {})
os_d = sp.get("osDisk", {}) or {}
out("OSDISK", f"{os_d.get('caching','')};{(os_d.get('managedDisk') or {}).get('storageAccountType','')};{os_d.get('diskSizeGB','')}")
disks = []
for x in sp.get("dataDisks", []) or []:
    disks.append(";".join(str(v) for v in [
        x.get("lun",""), x.get("name",""), x.get("caching",""),
        (x.get("managedDisk") or {}).get("storageAccountType",""),
        x.get("diskSizeGB",""), x.get("writeAcceleratorEnabled","")]))
out("DATADISKS", "|".join(disks))
PY
)
eval "$IMDS_PARSED"
pass AZ-001 "Azure IMDS" "VM $VM_NAME, size $VM_SIZE, region $VM_LOCATION, zone ${VM_ZONE:-none}, RG $VM_RG"
info AZ-002 "Image: $IMG"
if [[ -n "$VM_ZONE" ]]; then
    info AZ-003 "Deployed in availability zone $VM_ZONE"
elif [[ -n "$VM_PPG" ]]; then
    info AZ-003 "Deployed in a proximity placement group"
else
    info AZ-003 "No availability zone: check availability set / HA design"
fi

# ---------------------------------------------------------------------------
# 2. Guest OS supported on Azure (1928533)
# ---------------------------------------------------------------------------
section "Guest OS support on Azure"
OS_ID=$( [[ -r "$OS_RELEASE_FILE" ]] && . "$OS_RELEASE_FILE"; echo "${ID:-}")
OS_VERSION_ID=$( [[ -r "$OS_RELEASE_FILE" ]] && . "$OS_RELEASE_FILE"; echo "${VERSION_ID:-}")
OS_VARIANT=$( [[ -r "$OS_RELEASE_FILE" ]] && . "$OS_RELEASE_FILE"; echo "${VARIANT_ID:-}")
# SLES for SAP reports ID="sles" + VARIANT_ID="sles-sap" (baseproduct -> SLES_SAP.prod)
base_product=$(basename "$(readlink -f "${PREFLIGHT_PRODUCTS_DIR:-/etc/products.d}/baseproduct" 2>/dev/null)" 2>/dev/null)
if [[ "$OS_ID" == "sles" ]] && [[ "$OS_VARIANT" == "sles-sap" || "$base_product" == "SLES_SAP.prod" ]]; then
    OS_ID="sles_sap"
fi
OS_MAJOR="${OS_VERSION_ID%%.*}"
if [[ "$OS_VERSION_ID" == *.* ]]; then SP="${OS_VERSION_ID#*.}"; else SP=0; fi
[[ "$SP" =~ ^[0-9]+$ ]] || SP=0

if [[ "$OS_ID" == "sles_sap" && "$OS_MAJOR" == "15" && "$SP" -le 7 ]]; then
    pass AZ-010 "note 1928533" "SLES for SAP 15 SP$SP is supported on Azure (up to SP7)"
elif [[ "$OS_ID" == "sles_sap" && "$OS_MAJOR" == "16" ]]; then
    pass AZ-010 "note 1928533" "SLES for SAP 16 is supported on Azure"
elif [[ "$OS_ID" == "sles" && "$OS_MAJOR" == "15" && "$SP" -le 7 ]]; then
    warn AZ-010 "note 1928533" "Plain SLES 15 SP$SP is supported on Azure (up to SP7) but with kernel prerequisites from note 3123142 (not reviewed); SLES for SAP is preferred"
elif [[ "$OS_ID" == "sles" && "$OS_MAJOR" == "16" ]]; then
    warn AZ-010 "note 1928533" "Plain SLES 16 is supported on Azure with kernel prerequisites from note 3123142 (not reviewed)"
else
    fail AZ-010 "note 1928533" "Guest OS '$OS_ID $OS_VERSION_ID' not covered by this check"
fi

# ---------------------------------------------------------------------------
# 3. VM type (1928533 / SAP HANA Hardware Directory)
# ---------------------------------------------------------------------------
section "VM type"

# Constrained vCPU sizes: Standard_E8-4ds_v5 -> Standard_E8ds_v5 (1928533 "Additional scenarios a")
BASE_SIZE=$(sed -E 's/^(Standard_[A-Z]+[0-9]+)-[0-9]+/\1/' <<<"$VM_SIZE")
vm_category=""; vm_min_sp="-"; vm_gen2="no"; vm_min_osdisk="-"
if [[ -r "$VM_LIST" ]]; then
    read -r vm_category vm_min_sp vm_gen2 vm_min_osdisk < <(awk -v s="$VM_SIZE" -v b="$BASE_SIZE" \
        '!/^#/ && ($1==s || $1==b) {print $2, $3, $4, $5; exit}' "$VM_LIST")
    vm_min_sp="${vm_min_sp:--}"; vm_gen2="${vm_gen2:-no}"; vm_min_osdisk="${vm_min_osdisk:--}"
else
    warn AZ-020 "note 1928533" "VM list file $VM_LIST not found"
fi
size_label="$VM_SIZE"; [[ "$BASE_SIZE" != "$VM_SIZE" ]] && size_label="$VM_SIZE (constrained vCPU of $BASE_SIZE)"

if [[ "$PROFILE" == "app" ]]; then
    case "$vm_category" in
        current)        pass AZ-020 "note 1928533 v204" "$size_label supported for SAP application layer" ;;
        previous-gen)   warn AZ-020 "note 1928533 v204" "$size_label supported but previous generation: SAP recommends migrating to current series" ;;
        appserver-only) warn AZ-020 "note 1928533 v204" "$size_label has no Premium Storage: supported ONLY as application server / dialog instance" ;;
        retired)        fail AZ-020 "note 1928533 v204" "$size_label has been retired by Microsoft" ;;
        *)              fail AZ-020 "note 1928533 v204" "$size_label is NOT listed as supported for SAP" ;;
    esac
else
    if [[ "$vm_category" == "appserver-only" || "$vm_category" == "retired" ]]; then
        fail AZ-020 "note 1928533 v204" "$size_label ($vm_category) is not valid for a database"
    fi
    hana_entries=0
    [[ -r "$HANA_LIST" ]] && hana_entries=$(grep -cvE '^\s*(#|$)' "$HANA_LIST")
    hana_workloads=""
    [[ -r "$HANA_LIST" ]] && hana_workloads=$(awk -v s="$VM_SIZE" '!/^#/ && $1==s {print $2; exit}' "$HANA_LIST")
    if (( hana_entries == 0 )); then
        warn AZ-021 "SAP HANA HW Directory" "HANA certified list ($HANA_LIST) not available or empty: verify $VM_SIZE manually in the SAP HANA Hardware Directory"
    elif [[ -z "$hana_workloads" ]]; then
        fail AZ-021 "SAP HANA HW Directory" "$VM_SIZE is NOT certified for SAP HANA (not in $HANA_LIST)"
    elif [[ -n "$HANA_WORKLOAD" ]]; then
        if [[ ",$hana_workloads," == *",$HANA_WORKLOAD,"* ]]; then
            pass AZ-021 "SAP HANA HW Directory" "$VM_SIZE certified for HANA workload $HANA_WORKLOAD (certified: $hana_workloads)"
        else
            fail AZ-021 "SAP HANA HW Directory" "$VM_SIZE is NOT certified for HANA workload $HANA_WORKLOAD (certified only: $hana_workloads)"
        fi
    elif [[ "$hana_workloads" == "b1" ]]; then
        fail AZ-021 "SAP HANA HW Directory" "$VM_SIZE is certified for SAP Business One only"
    else
        pass AZ-021 "SAP HANA HW Directory" "$VM_SIZE certified for SAP HANA: $hana_workloads (use --hana-workload to check yours)"
    fi
fi

# Restrictions per VM series from the "Remark" column of 1928533
if [[ -n "$vm_category" ]]; then
    if [[ "$vm_min_sp" != "-" && "$OS_MAJOR" == "15" ]]; then
        if (( SP >= vm_min_sp )); then
            pass AZ-022 "note 1928533 v204" "This VM series requires at least SLES 15 SP$vm_min_sp (running SP$SP)"
        else
            fail AZ-022 "note 1928533 v204" "This VM series requires at least SLES 15 SP$vm_min_sp (running SP$SP)"
        fi
    fi
    if [[ "$vm_gen2" == "yes" ]]; then
        if [[ -d /sys/firmware/efi ]]; then
            pass AZ-023 "note 1928533 v204" "VM series supported only as Gen2 VM: VM boots with UEFI (Gen2)"
        else
            fail AZ-023 "note 1928533 v204" "VM series supported only as Gen2 VM, but this VM boots with BIOS (Gen1)"
        fi
    fi
    if [[ "$vm_min_osdisk" != "-" ]]; then
        osdisk_gb="${OSDISK##*;}"
        if [[ "$osdisk_gb" =~ ^[0-9]+$ ]] && (( osdisk_gb >= vm_min_osdisk )); then
            pass AZ-024 "note 1928533 v204" "OS disk ${osdisk_gb} GB >= minimum base VHD size ${vm_min_osdisk} GB for this VM series"
        else
            fail AZ-024 "note 1928533 v204" "OS disk ${osdisk_gb:-?} GB < minimum base VHD size ${vm_min_osdisk} GB for this VM series"
        fi
    fi
fi

# 1928533: Standard_M832ixs_v2 on SLES 15 SP4 -> kernel 5.14.21-150400.24.55 or later recommended
if [[ "$VM_SIZE" == "Standard_M832ixs_v2" && "$OS_MAJOR" == "15" && "$SP" == "4" ]]; then
    krel=$(rpm -q --qf '%{VERSION}-%{RELEASE}\n' -f "/boot/vmlinuz-$(uname -r)" 2>/dev/null | grep -v 'not owned' | head -n1)
    [[ -n "$krel" ]] || { krel=$(uname -r); krel="${krel%-*}"; }
    if [[ "$(printf '%s\n%s\n' "$krel" "5.14.21-150400.24.55" | sort -V | head -n1)" == "5.14.21-150400.24.55" ]]; then
        pass AZ-025 "note 1928533 v204" "Kernel $krel >= 5.14.21-150400.24.55 (recommended for Standard_M832ixs_v2)"
    else
        warn AZ-025 "note 1928533 v204" "Kernel $krel: update to >= 5.14.21-150400.24.55 recommended for Standard_M832ixs_v2"
    fi
fi

# ---------------------------------------------------------------------------
# 4. Accelerated Networking
#    With AN, the Mellanox/MANA virtual function is enslaved to the hv_netvsc
#    interface and shows up as /sys/class/net/<if>/lower_<vf>.
# ---------------------------------------------------------------------------
section "Accelerated Networking"
nic_count=0
for ifpath in /sys/class/net/*; do
    ifname=$(basename "$ifpath")
    [[ -e "$ifpath/device/driver" ]] || continue
    driver=$(basename "$(readlink -f "$ifpath/device/driver")")
    [[ "$driver" == "hv_netvsc" ]] || continue
    nic_count=$((nic_count + 1))
    vf=$(ls -d "$ifpath"/lower_* 2>/dev/null | head -n1)
    if [[ -n "$vf" ]]; then
        vf_name="${vf##*/lower_}"
        vf_driver=$(basename "$(readlink -f "/sys/class/net/$vf_name/device/driver" 2>/dev/null)" 2>/dev/null)
        pass AZ-030 "MS docs / note 2015553 (not reviewed)" "$ifname: Accelerated Networking active (VF $vf_name, driver ${vf_driver:-unknown})"
    else
        fail AZ-030 "MS docs / note 2015553 (not reviewed)" "$ifname: Accelerated Networking NOT active (no VF attached)"
    fi
done
(( nic_count == 0 )) && warn AZ-030 "MS docs" "No hv_netvsc interfaces found: cannot check Accelerated Networking"

# ---------------------------------------------------------------------------
# 5. Azure Extension for SAP (Enhanced Monitoring) - 2191498
# ---------------------------------------------------------------------------
section "Azure Extension for SAP (2191498)"
new_ext=$(ls -d /var/lib/waagent/Microsoft.AzureCAT.AzureEnhancedMonitoring.MonitorX64Linux-* 2>/dev/null | sort -V | tail -n1)
old_ext=$(ls -d /var/lib/waagent/Microsoft.OSTCExtensions.AzureEnhancedMonitorForLinux-* 2>/dev/null | sort -V | tail -n1)

ext_status() {  # prints the status of the latest .status file of an extension dir
    local f
    f=$(ls -t "$1"/status/*.status 2>/dev/null | head -n1)
    [[ -n "$f" ]] || { echo "unknown"; return; }
    python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
print(d[0]["status"]["status"] if isinstance(d,list) else "unknown")' "$f" 2>/dev/null || echo "unknown"
}

if systemctl is-active --quiet waagent 2>/dev/null; then
    pass AZ-040 "MS docs" "Azure Linux agent (waagent) running"
else
    fail AZ-040 "MS docs" "Azure Linux agent (waagent) not running: VM extensions cannot work"
fi

if [[ -n "$new_ext" ]]; then
    st=$(ext_status "$new_ext")
    if [[ "$st" == "success" ]]; then
        pass AZ-041 "note 2191498" "New Azure Extension for SAP installed (${new_ext##*/}), status $st"
    else
        fail AZ-041 "note 2191498" "New Azure Extension for SAP installed but status is '$st'"
    fi
    if curl -s --max-time 5 --noproxy '*' -o /dev/null -w '%{http_code}' http://127.0.0.1:11812/azure4sap/metrics 2>/dev/null | grep -q '^200$'; then
        pass AZ-042 "MS docs" "Extension metrics endpoint answers (127.0.0.1:11812/azure4sap/metrics)"
    else
        warn AZ-042 "MS docs" "Extension metrics endpoint 127.0.0.1:11812/azure4sap/metrics does not answer"
    fi
elif [[ -n "$old_ext" ]]; then
    warn AZ-041 "note 2191498" "Only the OLD Enhanced Monitoring extension is installed: the new VM Extension for SAP is recommended"
else
    fail AZ-041 "note 2191498" "Azure Extension for SAP not installed: SAP requires it for support of SAP on Azure VMs"
fi

# SAP Host Agent: >= 7.21 PL47 for the new extension, >= 7.21 PL14 for the old one (2191498)
if [[ -z "$new_ext" && -n "$old_ext" ]]; then ha_min_pl=14; else ha_min_pl=47; fi
hostexec=/usr/sap/hostctrl/exe/saphostexec
if [[ -x "$hostexec" ]]; then
    ha_out=$("$hostexec" -version 2>/dev/null)
    ha_rel=$(awk -F'[[:space:]]+' 'tolower($0) ~ /kernel release/ {print $NF; exit}' <<<"$ha_out")
    ha_pl=$(awk -F'[[:space:]]+' 'tolower($0) ~ /patch number/ {print $NF; exit}' <<<"$ha_out")
    if [[ "$ha_rel" =~ ^[0-9]+$ && "$ha_pl" =~ ^[0-9]+$ ]]; then
        if (( ha_rel > 721 || (ha_rel == 721 && ha_pl >= ha_min_pl) )); then
            pass AZ-043 "note 2191498" "SAP Host Agent $ha_rel PL$ha_pl (>= 7.21 PL$ha_min_pl)"
        else
            fail AZ-043 "note 2191498" "SAP Host Agent $ha_rel PL$ha_pl < 7.21 PL$ha_min_pl required for the Azure extension"
        fi
    else
        warn AZ-043 "note 2191498" "Could not read SAP Host Agent version"
    fi
else
    info AZ-043 "SAP Host Agent not installed yet (needs >= 7.21 PL47 for the new extension, note 2191498)"
fi

# ---------------------------------------------------------------------------
# 6. Managed disks: type, caching, Write Accelerator
# ---------------------------------------------------------------------------
section "Disks"

IFS=';' read -r os_cache os_type os_size <<<"$OSDISK"
if [[ "$os_type" == "Standard_LRS" ]]; then
    warn AZ-050 "note 1928533" "OS disk is Standard HDD ($os_type): support for Standard Storage is limited"
else
    pass AZ-050 "note 1928533" "OS disk: $os_type, ${os_size} GB, caching $os_cache"
fi

lun_mounts() {  # mount points that live on the disk with this LUN
    local dev
    dev=$(readlink -f "/dev/disk/azure/scsi1/lun$1" 2>/dev/null)
    [[ -b "$dev" ]] || { echo "?"; return; }
    lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | grep -v '^$' | sort -u | paste -sd, - | sed 's/^$/-/'
}

# Caching / Write Accelerator rules are evaluated per file system, using the
# mount points found on each LUN (LVM included):
#   /hana/data, /hana/log  -> ReadWrite caching never allowed (FAIL)
#   /hana/log on Premium SSD (v1) in M-series -> Write Accelerator expected
#   Write Accelerator on anything other than /hana/log -> not intended (WARN)
#   other file systems (/hana/shared, /usr/sap, ...) -> no caching rule here
rw_dblog=""; rw_unknown=""; std_disks=""
log_premium=""; log_no_wa=""; wa_other=""
is_true() { [[ "$1" == "True" || "$1" == "true" ]]; }
if [[ -z "$DATADISKS" ]]; then
    warn AZ-051 "MS docs" "No data disks attached (SAP / database file systems should be on data disks)"
else
    IFS='|' read -r -a disk_list <<<"$DATADISKS"
    for d in "${disk_list[@]}"; do
        IFS=';' read -r lun name caching type size wa <<<"$d"
        mounts=$(lun_mounts "$lun")
        info AZ-051 "LUN $lun $name: $type ${size}GB caching=$caching WA=$wa mounts=${mounts:-?}"
        on_dblog=0; on_log=0
        [[ ",$mounts," =~ ,/hana/(data|log)(/[^,]*)?, ]] && on_dblog=1
        [[ ",$mounts," =~ ,/hana/log(/[^,]*)?, ]] && on_log=1
        if [[ "$caching" == "ReadWrite" ]]; then
            if (( on_dblog == 1 )); then rw_dblog+="lun$lun($mounts) "
            elif [[ "$mounts" == "?" || "$mounts" == "-" || -z "$mounts" ]]; then rw_unknown+="lun$lun "
            fi
        fi
        if (( on_log == 1 )) && [[ "$type" == "Premium_LRS" || "$type" == "Premium_ZRS" ]]; then
            log_premium+="lun$lun "
            is_true "$wa" || log_no_wa+="lun$lun "
        fi
        if is_true "$wa" && (( on_log == 0 )); then wa_other+="lun$lun(${mounts:-?}) "; fi
        [[ "$type" == "Standard_LRS" || "$type" == "StandardSSD_LRS" || "$type" == "StandardSSD_ZRS" ]] && std_disks+="lun$lun($type) "
    done

    if [[ -n "$rw_dblog" ]]; then
        fail AZ-052 "MS docs" "ReadWrite caching on HANA data/log disks: ${rw_dblog% } (must be None or ReadOnly for data, None for log)"
    elif [[ -n "$rw_unknown" ]]; then
        warn AZ-052 "MS docs" "ReadWrite caching on disks with no known mount point: ${rw_unknown% } (check they will not hold HANA data/log)"
    else
        pass AZ-052 "MS docs" "No ReadWrite caching on HANA data/log disks"
    fi

    if [[ -n "$std_disks" ]]; then
        if [[ "$PROFILE" == "hana" ]]; then
            fail AZ-053 "note 1928533" "Standard storage data disks on a HANA VM: ${std_disks% }"
        else
            warn AZ-053 "note 1928533" "Standard storage data disks (limited support): ${std_disks% }"
        fi
    else
        pass AZ-053 "note 1928533" "All data disks are Premium SSD / Premium SSD v2 / Ultra"
    fi

    if [[ "$VM_SIZE" == Standard_M* && -n "$log_premium" ]]; then
        if [[ -z "$log_no_wa" ]]; then
            pass AZ-054 "MS docs" "Write Accelerator enabled on all /hana/log Premium SSD disks: ${log_premium% }"
        else
            warn AZ-054 "MS docs" "M-series: /hana/log Premium SSD disks without Write Accelerator: ${log_no_wa% }"
        fi
    fi
    if [[ -n "$wa_other" ]]; then
        warn AZ-055 "MS docs" "Write Accelerator enabled on disks not used for /hana/log: ${wa_other% } (WA is intended for /hana/log only)"
    fi
fi

# ---------------------------------------------------------------------------
# 7. Time synchronisation with the Azure host
# ---------------------------------------------------------------------------
section "Time synchronisation"
if grep -Eqs '^\s*refclock\s+PHC\s+/dev/ptp_hyperv' /etc/chrony.conf /etc/chrony.d/*.conf; then
    pass AZ-060 "MS docs" "chrony uses the Hyper-V PTP clock (/dev/ptp_hyperv)"
else
    warn AZ-060 "MS docs" "chrony is not configured with 'refclock PHC /dev/ptp_hyperv' (recommended time source on Azure)"
fi

# ---------------------------------------------------------------------------
# 8. Optional: confirmation from Azure Resource Manager
# ---------------------------------------------------------------------------
if (( WITH_AZ == 1 )); then
    section "Azure Resource Manager (az CLI)"
    if ! have az; then
        warn AZ-070 "az CLI" "Azure CLI not installed: skipping ARM checks"
    elif ! az account show >/dev/null 2>&1; then
        warn AZ-070 "az CLI" "Azure CLI not logged in (az login / az login --identity): skipping ARM checks"
    else
        nic_ids=$(az vm show --ids "$VM_RESOURCE_ID" --query 'networkProfile.networkInterfaces[].id' -o tsv 2>/dev/null)
        for nic in $nic_ids; do
            an=$(az network nic show --ids "$nic" --query enableAcceleratedNetworking -o tsv 2>/dev/null)
            if [[ "$an" == "true" ]]; then
                pass AZ-071 "az CLI" "NIC ${nic##*/}: enableAcceleratedNetworking=true"
            else
                fail AZ-071 "az CLI" "NIC ${nic##*/}: enableAcceleratedNetworking=${an:-unknown}"
            fi
        done
        ext=$(az vm extension list --vm-name "$VM_NAME" --resource-group "$VM_RG" --subscription "$VM_SUB" \
              --query "[?typePropertiesType=='MonitorX64Linux'].provisioningState | [0]" -o tsv 2>/dev/null)
        if [[ "$ext" == "Succeeded" ]]; then
            pass AZ-072 "note 2191498" "Azure Extension for SAP provisioningState=Succeeded in ARM"
        else
            warn AZ-072 "note 2191498" "Azure Extension for SAP not found or not Succeeded in ARM (${ext:-not found})"
        fi
    fi
fi

finish
