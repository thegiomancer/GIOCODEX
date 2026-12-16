#!/usr/bin/env bash
#=================================================================================================================================================
#chaoscontrolmon.sh
#=================================================================================================================================================
#This bash script was designed to monitor local hard disks on Linux systems and send a Gotify notification so manual review would not be needed.
#The script is designed to be ran as root and called via cron job.
#The script assumes smartmontools is installed so calls via smartctl can be made.
#It should be ran with a single argument as the device intending to run against. For example: 'chaoscontrolmon.sh /dev/sda'
#If no argument is supplied or the specified disk cannot be detected and the auto-detect mechanism fails, the script defaults to /dev/sda.
#The notifications use the same layout as chaoscontrolmon.ps1 and chaoscontrolmon.py:
 #When the disk changes:
  #Title:   Disk <device path> changed for <hostname>
  #Message: Device, Model, Serial, Size, Health (old -> new), then each changed SMART attribute (old -> new).
 #When the script fails (on every failed run):
  #Title:   Disk <device path> check failed for <hostname>
  #Message: Device, then the reason for the failure.
#Health is smartctl's PASSED/FAILED result. For NVMe disks a CrystalDiskInfo-style percentage is added, worked out as 100 minus "Percentage Used".
#Warnings smartctl reports in its exit status (disk failing, attributes at or below threshold, errors in the device or self-test logs)
#are tracked as "smartctl warnings", so they are reported when they appear or change.
#The snapshot is only updated after Gotify accepts the notification, so a change is reported again on the next run if sending fails.
#Testing options, set as environment variables (not needed for normal use):
 #CCM_DATA_DIR=<folder>   Keep snapshots in another folder.
 #CCM_SMARTCTL=<command>  Run another smartctl command, for example a script that prints saved smartctl output.
 #CCM_DRY_RUN=1           Print the notifications instead of sending them.
#=================================================================================================================================================

#=================================================================================================================================================
# Variables
#=================================================================================================================================================
#Strict mode: exit on error (-e), error on unset variables (-u), fail pipelines on first error (-o pipefail), and run the ERR trap below
#for errors inside functions too (-E):
set -Eeuo pipefail

#The system device - this is input from the first argument of the command that ran this script:
DEVICE="${1:-}"
#This is the directory which saved snapshots of smarctl are placed for comparison:
DATA_DIR="${CCM_DATA_DIR:-/var/lib/chaoscontrolmon}"
#The smartctl command:
SMARTCTL="${CCM_SMARTCTL:-smartctl}"
#Print the notifications instead of sending them when set to 1:
DRY_RUN="${CCM_DRY_RUN:-0}"

#Gotify base URL:
GOTIFY_URL="notify.domain.com"
#Gotify token:
GOTIFY_TOKEN="H4HG0771M"

#Hostname of this computer, shown in the notification title (bash sets HOSTNAME itself, including under cron):
HOST_NAME="${HOSTNAME:-$(uname -n)}"

#SMART attributes to monitor (case-insensitive, matched against smartctl attribute names):
WATCH_ATTRS=(
    "Uncorrectable_Sector_Ct"
    "Wear_Leveling_Count"
    "SSD_Life_Left"
    "Percent_Lifetime_Remain"
    "Percentage Used"
    "Media and Data Integrity Errors"
    "UDMA_CRC_Error_Count"
    "Media_Wearout_Indicator"
    "Reallocated_Sector_Ct"
    "Reported_Uncorrect"
    "Current_Pending_Sector"
    "Offline_Uncorrectable"
    "Critical Warning"
    "Available Spare"
)

#=================================================================================================================================================
#Notifications
#=================================================================================================================================================
#Send a Gotify notification. Returns 0 if Gotify accepted it:
#--form-string sends the text as-is, so characters like @ < ; in it are not treated specially.
send_gotify() {
    local title="$1" message="$2"
    if [[ "$DRY_RUN" == "1" ]]; then
        printf 'TITLE: %s\n%s\n' "$title" "$message"
        return 0
    fi
    curl -X POST -fs -o /dev/null --retry 1 "https://${GOTIFY_URL}/message?token=${GOTIFY_TOKEN}" --form-string "title=${title}" --form-string "message=${message}" &> /dev/null
}

#Report a failure to Gotify with the reason, then stop:
fail() {
    trap - ERR
    local reason="$1"
    if [[ "$EUID" -ne 0 ]]; then
        reason="${reason} (The script is running as $(id -un), not root. smartctl and ${DATA_DIR} need root.)"
    fi
    echo "Chaoscontrolmon failed: ${reason}" >&2
    if ! send_gotify "Disk ${DEVICE:-(not detected)} check failed for ${HOST_NAME}" "$(printf 'Device: %s\nReason: %s' "${DEVICE:-(not detected)}" "$reason")"; then
        echo "The failure notification could not be sent to Gotify either." >&2
    fi
    exit 1
}

#Any unexpected error stops the script and is reported to Gotify with the command that failed:
trap 'fail "Unexpected error on line ${LINENO}: \"${BASH_COMMAND}\" exited with code $?."' ERR

#=================================================================================================================================================
#Auto-Detection of Disk
#=================================================================================================================================================
#Auto-detect device if not provided via argument. Detection first checks for local NVME then SSD then HDD:
if [[ -z "$DEVICE" ]]; then
    #Try NVME first:
    DEVICE=$(lsblk -dno NAME,TRAN 2>/dev/null | awk '$2=="nvme"{print "/dev/"$1; exit}' || true)
    #Try SATA SSDs (non-rotational SATA devices):
    if [[ -z "$DEVICE" ]]; then
        for dev in $(lsblk -dno NAME,TRAN 2>/dev/null | awk '$2=="sata"{print $1}' || true); do
            rota=$(cat "/sys/block/${dev}/queue/rotational" 2>/dev/null || echo "1")
            if [[ "$rota" == "0" ]]; then
                DEVICE="/dev/${dev}"
                break
            fi
        done
    fi
    #Fall back to any HDD (rotational SATA device):
    if [[ -z "$DEVICE" ]]; then
        DEVICE=$(lsblk -dno NAME,TRAN 2>/dev/null | awk '$2=="sata"{print "/dev/"$1; exit}' || true)
    fi
    #If no argument supplied and no disks are able to be auto-detected, default to /dev/sda:
    [[ -n "$DEVICE" ]] || DEVICE="/dev/sda"
fi

#=================================================================================================================================================
#SMART Data Collection
#=================================================================================================================================================
#Specify per-device snapshot file (e.g. nvme0n1.state.txt, sda.state.txt):
DEV_NAME=$(basename "$DEVICE")
#Identify snapshot file:
STATE_FILE="$DATA_DIR/${DEV_NAME}.state.txt"

#Create the directory specified if it does not yet exist else do nothing if it does exist:
mkdir -p "$DATA_DIR" 2>/dev/null || fail "The snapshot folder ${DATA_DIR} could not be created."

#Build a lower-case match pattern from the watch list:
PATTERN=$(IFS="|"; echo "${WATCH_ATTRS[*]}" | tr '[:upper:]' '[:lower:]')

#Grab current SMART data and smartctl's exit status:
SMART_RC=0
SMART_OUTPUT=$("$SMARTCTL" -a "$DEVICE" 2>&1) || SMART_RC=$?

#smartctl's exit status is a bitmask. Bits 0 and 1 mean it could not run or could not open the disk:
if (( SMART_RC == 127 )); then
    fail "smartctl was not found. Install smartmontools."
fi
if (( SMART_RC & 3 )); then
    LAST_LINE=$(printf '%s\n' "$SMART_OUTPUT" | awk 'NF{line=$0} END{print line}')
    fail "smartctl could not read ${DEVICE} (exit code ${SMART_RC}): ${LAST_LINE}"
fi

#Bits 2 to 7 are warnings about the disk, kept as one "smartctl warnings" value:
WARNINGS=()
(( SMART_RC & 4 ))   && WARNINGS+=("a SMART command failed or returned a checksum error")
(( SMART_RC & 8 ))   && WARNINGS+=("SMART status is DISK FAILING")
(( SMART_RC & 16 ))  && WARNINGS+=("prefail attributes are at or below threshold")
(( SMART_RC & 32 ))  && WARNINGS+=("attributes were at or below threshold in the past")
(( SMART_RC & 64 ))  && WARNINGS+=("the device error log has errors")
(( SMART_RC & 128 )) && WARNINGS+=("the self-test log has errors")
WARNING_TEXT=$(IFS=";"; echo "${WARNINGS[*]:-}" | sed 's/;/; /g')

#Parse the smartctl output into "key<TAB>value" lines:
#@model, @serial, @size and @health hold the disk details; every other line is a watched attribute.
#ATA/SATA attribute rows look like "  5 Reallocated_Sector_Ct 0x0033 100 100 010 Pre-fail Always - 0" and are shown as "100 (raw 0)".
#NVMe attribute lines look like "Percentage Used: 41%" and are shown as "41" (percent signs dropped, hex such as 0x00 shown as decimal),
#so they read the same as the CrystalDiskInfo values on Windows.
PARSED=$(printf '%s\n' "$SMART_OUTPUT" | awk -v pattern="$PATTERN" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    function hex2dec(h,    i, c, d, n) {
        h = tolower(h); sub(/^0x/, "", h); n = 0
        for (i = 1; i <= length(h); i++) { c = substr(h, i, 1); d = index("0123456789abcdef", c) - 1; if (d < 0) return h; n = n * 16 + d }
        return n
    }
    function bracket(s) { if (match(s, /\[[^]]*\]/)) return substr(s, RSTART + 1, RLENGTH - 2); return trim(s) }
    function after_colon(s) { return trim(substr(s, index(s, ":") + 1)) }
    {
        line = $0
        low = tolower(line)
        if (model == "" && (low ~ /^model number:/ || low ~ /^device model:/ || low ~ /^product:/)) { model = after_colon(line); next }
        if (serial == "" && low ~ /^serial number:/) { serial = after_colon(line); next }
        if (low ~ /^total nvm capacity:/ || low ~ /^user capacity:/) { size = bracket(after_colon(line)); next }
        if (size == "" && low ~ /^namespace 1 size\/capacity:/) { size = bracket(after_colon(line)); next }
        if (low ~ /^smart overall-health self-assessment test result:/ || low ~ /^smart health status:/) { health = after_colon(line); next }
        #ATA/SATA attribute table row:
        if ($1 ~ /^[0-9]+$/ && $3 ~ /^0x[0-9a-fA-F]+$/ && NF >= 10) {
            name = $2
            if (tolower(name) ~ pattern) {
                raw = $10
                for (i = 11; i <= NF; i++) raw = raw " " $i
                printf "%s\t%d (raw %s)\n", name, $4 + 0, raw
            }
            next
        }
        #NVMe "Name: value" line:
        if (index(line, ":") > 1 && line !~ /^[ \t]/) {
            name = trim(substr(line, 1, index(line, ":") - 1))
            if (tolower(name) ~ pattern) {
                value = after_colon(line)
                sub(/%$/, "", value)
                if (value ~ /^0x[0-9a-fA-F]+$/) value = hex2dec(value)
                printf "%s\t%s\n", name, value
                if (tolower(name) == "percentage used") pu = value
            }
        }
    }
    END {
        #CrystalDiskInfo-style health percentage for NVMe disks: 100 minus Percentage Used (never below 0):
        if (health != "" && pu ~ /^[0-9]+$/) { pct = 100 - pu; if (pct < 0) pct = 0; health = health " (" pct " %)" }
        printf "@model\t%s\n@serial\t%s\n@size\t%s\n@health\t%s\n", model, serial, size, health
    }
')

#Pull out the disk details:
MODEL=$(printf '%s\n' "$PARSED" | awk -F'\t' '$1=="@model"{print $2}')
SERIAL=$(printf '%s\n' "$PARSED" | awk -F'\t' '$1=="@serial"{print $2}')
SIZE=$(printf '%s\n' "$PARSED" | awk -F'\t' '$1=="@size"{print $2}')
HEALTH=$(printf '%s\n' "$PARSED" | awk -F'\t' '$1=="@health"{print $2}')

#If smartctl returned no health result and no attributes, stop here rather than saving an empty snapshot:
ATTRS=$(printf '%s\n' "$PARSED" | grep -v '^@' || true)
if [[ -z "$HEALTH" && -z "$ATTRS" ]]; then
    fail "smartctl returned no SMART health result or watched attributes for ${DEVICE} (exit code ${SMART_RC})."
fi

#Current snapshot: the health status first, then the watched attributes, then any smartctl warnings:
CURRENT=$(printf 'Health\t%s\n' "$HEALTH"
          [[ -z "$ATTRS" ]] || printf '%s\n' "$ATTRS"
          [[ -z "$WARNING_TEXT" ]] || printf 'smartctl warnings\t%s\n' "$WARNING_TEXT")

#If the snapshot file does not exist, this is identified as the first run so a snapshot is taken and the script exits:
if [[ ! -f "$STATE_FILE" ]]; then
    printf '%s\n' "$CURRENT" > "$STATE_FILE"
    exit 0
fi

#=================================================================================================================================================
#Comparison and Notification
#=================================================================================================================================================
#Compare current SMART data against previous snapshot:
PREVIOUS=$(cat "$STATE_FILE")

#If the health status, any watched attribute or the smartctl warnings changed:
if [[ "$CURRENT" != "$PREVIOUS" ]]; then
    #List every watched attribute whose value changed, appeared, or disappeared:
    CHANGES=$(awk -F'\t' '
        NR == FNR { if ($1 != "Health") { prev[$1] = $2; order[++n] = $1 }; next }
        $1 == "Health" { next }
        { cur[$1] = $2
          if (!($1 in prev)) print $1 ": (none) -> " $2
          else if (prev[$1] != $2) print $1 ": " prev[$1] " -> " $2 }
        END { for (i = 1; i <= n; i++) if (!(order[i] in cur)) print order[i] ": " prev[order[i]] " -> (none)" }
    ' <(printf '%s\n' "$PREVIOUS") <(printf '%s\n' "$CURRENT"))

    #Health status, old and new:
    PREV_HEALTH=$(printf '%s\n' "$PREVIOUS" | awk -F'\t' '$1=="Health"{print $2}')
    if [[ "$PREV_HEALTH" != "$HEALTH" ]]; then
        HEALTH_LINE="Health: ${PREV_HEALTH} -> ${HEALTH}"
    else
        HEALTH_LINE="Health: ${HEALTH} (no change)"
    fi
    if [[ -n "$CHANGES" ]]; then
        CHANGE_BLOCK=$(printf 'Changed attributes:\n%s' "$CHANGES")
    else
        CHANGE_BLOCK="Changed attributes: none"
    fi

    #Format the notification:
    TITLE="Disk ${DEVICE} changed for ${HOST_NAME}"
    MESSAGE=$(printf 'Device: %s\nModel: %s\nSerial: %s\nSize: %s\n%s\n\n%s' "$DEVICE" "$MODEL" "$SERIAL" "$SIZE" "$HEALTH_LINE" "$CHANGE_BLOCK")

    #Send the notification, and only then update the snapshot, so the change is reported again next run if sending fails:
    if send_gotify "$TITLE" "$MESSAGE"; then
        printf '%s\n' "$CURRENT" > "$STATE_FILE"
    else
        echo "Chaoscontrolmon: the change notification could not be sent to Gotify. The snapshot was not updated, so it will be sent again next run." >&2
        exit 1
    fi
fi
