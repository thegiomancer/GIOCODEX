#!/usr/bin/env bash
#=================================================================================================================================================
#gpuHealthMonitor-Gotify.sh
#=================================================================================================================================================
#This bash script was designed to watch an NVIDIA GPU on Linux for hardware and driver trouble and send a Gotify notification so manual review
#of logs would not be needed. NVIDIA cards have no smartctl, so it checks the next best things:
 #The GPU disappearing or the driver not answering (nvidia-smi -L fails or lists no GPU).
 #New driver error lines in the kernel log ("NVRM: Xid ...", "fallen off the bus", "RmInitAdapter failed"). Each line is reported once.
 #Memory related Xid codes get their own title: 48 double bit ECC error, 63 a memory row was swapped to a spare row, 64 that swap failed,
 #92 high single bit ECC error rate, 94/95 contained/uncontained memory error, 140 ECC unrecovered error, 171/172 DRAM/SRAM detail.
 #Any increase in the ECC error, Remapped Rows (rows swapped to spare memory) or Retired Pages counters, or a Pending/Failure/Repair flag.
#It is silent when nothing new is found. It keeps two small state files in /tmp (nothing on disk across reboots) so that "new" means new. The saved state is only updated after Gotify accepts the notification, so a finding is sent again on
#the next run if sending fails.
#The script is designed to be ran as root once a day, for example from cron or the Unraid User Scripts plugin ("Scheduled Daily").
#It needs nvidia-smi (NVIDIA driver), curl, sha256sum, awk and grep.
#The notifications:
 #Title:   <hostname> GPU health: new findings | GPU MEMORY ERROR (Xid n) | GPU MEMORY COUNTERS CHANGED | GPU NOT RESPONDING
 #Message: the GPU name, the new kernel log lines (first 25) and/or the counters that changed (old -> new), and the current ECC mode.
#Limits: with ECC off the card cannot detect memory bit flips, so the ECC counters stay N/A and rows are never remapped; only symptoms
#(driver errors, crashes, the GPU dropping out) can be seen. Kernel logs start fresh at reboot, so a line followed by a reboot before the
#daily run is missed.
#
#ECC decision (2026-12-19): ECC was left OFF on the GPU this script was written for (RTX 4000 Ada, 20 GB GDDR6), and this script is the
#mitigation. Recorded here so the reasoning travels with the script:
 #What ECC is: the card stores check bits for its memory. With ECC on, single bit errors are corrected and double bit errors are detected and
 #reported (NVIDIA: "Single bit ECC errors are automatically corrected by the HW and do not result in data corruption. Double bit errors are
 #detected but not corrected."). Workstation GDDR6 cards ship with it off.
 #Why off: on GDDR6 the check bits live in the card's own memory and take 1/16 of it (measured on RTX A6000: 49140 -> 46068 MiB; RTX A4000:
 #16378 -> 15352 MB). For a 20 GB card that is about 1.25 GiB (20475 -> about 19195 MiB, an estimate). The card runs local LLMs that need
 #every GB: two 30B models used 19.1 GB fully on the GPU and would spill to the CPU (several times slower) with ECC on.
 #What is given up: no correction or detection of memory bit flips, no error counters, no automatic row remapping. A silent wrong bit cannot
 #be seen by this script. NVIDIA's Rowhammer notice (July 2025) recommends system level ECC on Ada workstation cards; the exposure is low on a
 #home server that only runs its owner's own workloads.
 #What ECC on would give: corrected single bit errors, reported double bit errors (Xid 48), lifetime error counters that cannot be cleared
 #(useful warranty evidence), and row remapping to spare rows (Xid 63, up to 512 rows on Ada). Costs: about 1/16 of the memory and about
 #3-10% slower memory bound work such as token generation (measured on RTX A6000 for ML work; no LLM measurement found).
 #Reasons to turn it on later: this script starts reporting errors, the card is used for work where a wrong result matters, or memory is no
 #longer tight (for example after flash attention and a quantized KV cache free some).
 #How to turn it on (as root): nvidia-smi -i 0 -e 1 ("Reboot required."), check "nvidia-smi -q -d ECC" shows Pending: Enabled, reboot fully
 #(a GPU reset may not apply it), then check Current: Enabled and "nvidia-smi --query-gpu=memory.total --format=csv". The setting is stored
 #on the card and survives reboots and driver changes. To turn it off again: nvidia-smi -i 0 -e 0, then reboot.
 #Nothing in this script needs to change when ECC is turned on: the counter checks then report real numbers.
#
#Testing options, set as environment variables (not needed for normal use):
 #GHM_DATA_DIR=<folder>     Keep the state files in another folder.
 #GHM_NVSMI=<command>       Run another nvidia-smi command, for example a script that prints saved nvidia-smi output.
 #GHM_SYSLOG="<files>"      Read other kernel log files (space separated).
 #GHM_GOTIFY_BASE=<url>     Send to another Gotify base URL including the scheme, for example a local mock server.
 #GHM_DRY_RUN=1             Print the notifications instead of sending them.
#=================================================================================================================================================

#=================================================================================================================================================
# Variables
#=================================================================================================================================================
#Gotify base URL:
GOTIFY_URL="notify.domain.com"
#Gotify token:
GOTIFY_TOKEN="H4HG0771M"

#Folder for the small state files (lines already reported, last counter values). It only needs to live until the next reboot,
#because the kernel log starts fresh at reboot too, so the default is /tmp (RAM on Unraid and on most current Linux systems).
#After a reboot, a card counter that is already above 0 is reported once more, which doubles as a reminder:
DATA_DIR="${GHM_DATA_DIR:-/tmp/gpuhealthmon}"
#The nvidia-smi command:
NVSMI="${GHM_NVSMI:-nvidia-smi}"
#Kernel log files to search:
SYSLOG_FILES="${GHM_SYSLOG:-/var/log/syslog /var/log/syslog.1}"
#Gotify base URL with scheme (testing override):
GOTIFY_BASE="${GHM_GOTIFY_BASE:-https://${GOTIFY_URL}}"
#Print the notifications instead of sending them when set to 1:
DRY_RUN="${GHM_DRY_RUN:-0}"

#Hostname of this computer, shown in the notification title:
HOST_NAME="${HOSTNAME:-$(uname -n)}"
#Most kernel log lines shown in one notification:
MAX_LINES=25
#Xid codes that are about GPU memory (NVIDIA Xid catalog):
MEM_XIDS=" 48 63 64 92 94 95 140 171 172 "
#Kernel log lines worth reporting:
PATTERN='NVRM: Xid|fallen off the bus|RmInitAdapter failed|NVRM: GPU at PCI:.*(lost|fail)'

SEEN_FILE="$DATA_DIR/seen-lines.sha256"
COUNTERS_FILE="$DATA_DIR/counters.last"
FINDINGS=""
NEW_LINES=""
NEW_HASHES=""
MEM_HIT=""
PRIORITY=5
TITLE="$HOST_NAME GPU health: new findings"
mkdir -p "$DATA_DIR"
touch "$SEEN_FILE" "$COUNTERS_FILE"

#=================================================================================================================================================
# Functions
#=================================================================================================================================================
#Send a Gotify notification (title, message, priority). Returns 0 if Gotify accepted it:
send_gotify() {
    if [ "$DRY_RUN" = "1" ]; then
        printf 'DRY RUN notification (priority %s)\nTitle: %s\n%s\n' "$3" "$1" "$2"
        return 0
    fi
    #--form-string sends log text literally (an @ or < in a log line is never read as a file):
    curl -X POST -fs -o /dev/null --retry 1 -m 20 "${GOTIFY_BASE}/message?token=${GOTIFY_TOKEN}" \
        --form-string "title=$1" --form-string "message=$2" -F "priority=$3"
}

#=================================================================================================================================================
# 1. Is the GPU there and answering?
#=================================================================================================================================================
GPU_LIST="$($NVSMI -L 2>&1)"
if [ $? -ne 0 ] || ! echo "$GPU_LIST" | grep -q '^GPU '; then
    send_gotify "$HOST_NAME GPU health: GPU NOT RESPONDING" "nvidia-smi -L failed or listed no GPU:
$GPU_LIST
Check the NVIDIA driver and the kernel log (dmesg | grep -i nvrm)." 9 || echo "The failure notification could not be sent to Gotify." >&2
    exit 1
fi

#=================================================================================================================================================
# 2. New GPU driver errors in the kernel log (each line reported once)
#=================================================================================================================================================
for f in $SYSLOG_FILES; do
    [ -r "$f" ] || continue
    while IFS= read -r line; do
        h="$(printf '%s' "$line" | sha256sum | cut -d' ' -f1)"
        grep -q "^$h$" "$SEEN_FILE" && continue
        NEW_HASHES="$NEW_HASHES$h
"
        NEW_LINES="$NEW_LINES$line
"
    done < <(grep -E "$PATTERN" "$f")
done
if [ -n "$NEW_LINES" ]; then
    for x in $(printf '%s' "$NEW_LINES" | grep -oE 'Xid \(PCI:[^)]*\): [0-9]+' | grep -oE '[0-9]+$' | sort -u); do
        case "$MEM_XIDS" in *" $x "*) MEM_HIT="$MEM_HIT $x";; esac
    done
    COUNT=$(printf '%s' "$NEW_LINES" | grep -c .)
    if [ -n "$MEM_HIT" ]; then
        TITLE="$HOST_NAME GPU health: GPU MEMORY ERROR (Xid$MEM_HIT)"; PRIORITY=9
    else
        PRIORITY=7
    fi
    FINDINGS="$FINDINGS
New kernel log lines ($COUNT, first $MAX_LINES shown):
$(printf '%s' "$NEW_LINES" | head -n $MAX_LINES)
"
fi

#=================================================================================================================================================
# 3. Memory error, row remap and retired page counters (N/A while ECC is off)
#=================================================================================================================================================
#Flatten nvidia-smi -q output into "Section/Sub/Key=Value" lines, skipping the bank histogram:
NOW="$($NVSMI -q -d ECC,ROW_REMAPPER,PAGE_RETIREMENT 2>/dev/null | awk '
    /Bank Remap Availability Histogram/ { skip = 1; next }
    { match($0, /^ */); ind = RLENGTH }
    skip && ind <= hind { skip = 0 }
    skip { next }
    /^ *[A-Za-z].*:/ {
        key = $0; sub(/ *:.*/, "", key); sub(/^ */, "", key)
        val = $0; sub(/^[^:]*: */, "", val)
        path = ""; for (i = 0; i < ind; i++) if (i in sec) path = path sec[i] "/"
        print path key "=" val; next
    }
    /^ *[A-Za-z]/ { s = $0; sub(/^ */, "", s); sub(/ *$/, "", s); sec[ind] = s
        for (i in sec) if (i + 0 > ind) delete sec[i]
        if (s ~ /Histogram/) { skip = 1; hind = ind } }
')"
COUNTER_HITS=""
while IFS= read -r kv; do
    [ -z "$kv" ] && continue
    k="${kv%%=*}"; v="${kv#*=}"
    #Only the error, remap and retirement sections count (not "Attached GPUs" and the like):
    case "$k" in "ECC Errors/"*|"Remapped Rows"*|"Retired Pages"*) ;; *) continue;; esac
    old="$(grep -F "$k=" "$COUNTERS_FILE" | head -n1)"; old="${old#*=}"
    #Numbers: report any increase (first run: anything above 0):
    if [[ "$v" =~ ^[0-9]+$ ]]; then
        [[ "$old" =~ ^[0-9]+$ ]] || old=0
        [ "$v" -gt "$old" ] && COUNTER_HITS="$COUNTER_HITS$k: $old -> $v
"
    #Flags: Pending, Failure, Threshold Exceeded, Repair Pending turned Yes:
    elif [ "$v" = "Yes" ] && [ "$old" != "Yes" ]; then
        COUNTER_HITS="$COUNTER_HITS$k: Yes
"
    fi
done <<< "$NOW"
if [ -n "$COUNTER_HITS" ]; then
    [ -z "$MEM_HIT" ] && TITLE="$HOST_NAME GPU health: GPU MEMORY COUNTERS CHANGED"
    PRIORITY=9
    FINDINGS="$FINDINGS
Memory error / row remap / retired page counters (Remapped Rows = rows swapped to spare memory):
$COUNTER_HITS"
fi

#=================================================================================================================================================
# 4. Report (silent when nothing new), then save the state
#=================================================================================================================================================
if [ -n "$FINDINGS" ]; then
    MESSAGE="$(echo "$GPU_LIST" | head -n1)$FINDINGS
ECC mode: $($NVSMI --query-gpu=ecc.mode.current --format=csv,noheader 2>/dev/null || echo unknown)
Details: nvidia-smi -q -d ECC,ROW_REMAPPER ; grep NVRM /var/log/syslog"
    if ! send_gotify "$TITLE" "$MESSAGE" "$PRIORITY"; then
        echo "gpuHealthMonitor: the notification could not be sent to Gotify. Nothing was saved, so it will be sent again next run:$FINDINGS" >&2
        exit 2
    fi
    echo "gpuHealthMonitor: findings sent"
else
    echo "gpuHealthMonitor: OK, nothing new ($GPU_LIST)"
fi
#A dry run saves nothing, so the same findings show again on the next real run:
[ "$DRY_RUN" = "1" ] && exit 0
printf '%s' "$NEW_HASHES" >> "$SEEN_FILE"
printf '%s\n' "$NOW" > "$COUNTERS_FILE"
