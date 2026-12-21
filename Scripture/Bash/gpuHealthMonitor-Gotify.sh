#!/usr/bin/env bash
#=================================================================================================================================================
#gpuHealthMonitor-Gotify.sh
#=================================================================================================================================================
#This bash script was designed to watch an NVIDIA GPU on Linux (for example in an Unraid server) for hardware and driver trouble and send a
#Gotify notification so manual review of logs would not be needed. NVIDIA cards have no smartctl, so it checks the next best things.
#Every run it checks:
 #Problems, sent on every run for as long as they last:
  #The GPU disappeared or the driver does not answer (nvidia-smi -L fails or lists no GPU).
  #An ECC error, Remapped Rows (memory rows swapped to spare rows) or Retired Pages counter above 0, or a Pending, Failure, Threshold
  #Exceeded or Repair Pending flag set to Yes. These are lifetime counters kept by the card, so they are read fresh every run.
 #Events in the last WINDOW_HOURS, each with the time it happened:
  #NVIDIA driver error lines in the kernel log ("NVRM: Xid ...", "fallen off the bus", "RmInitAdapter failed"), first MAX_LINES lines.
  #Memory related Xid codes put "GPU MEMORY ERROR" in the title: 48 double bit ECC error, 63 a memory row was swapped to a spare row,
  #64 that swap failed, 92 high single bit ECC error rate, 94/95 contained/uncontained memory error, 140 ECC unrecovered error,
  #171/172 DRAM/SRAM detail.
#It is silent when there are no problems and no events.
#The script is designed to be ran as root every WINDOW_HOURS hours, for example from cron or the Unraid User Scripts plugin with the custom
#schedule "0 */8 * * *" for WINDOW_HOURS=8 (the same as btrfsPoolMonitor-Gotify). Once a day also works: set WINDOW_HOURS=24 and the
#schedule "0 7 * * *" (or any fixed daily time). If the schedule and WINDOW_HOURS differ, events are missed or reported twice. It saves nothing between runs, so it can also be ran by hand at any time; a run by hand shows the last WINDOW_HOURS too,
#so its events show again on the next scheduled run. A run that starts a little late or a reboot can repeat or miss a few events, and a
#notification that cannot be sent is not sent again; that is accepted to avoid storing any state.
#It needs nvidia-smi (NVIDIA driver), curl, GNU date, grep and an awk with mktime and strftime (gawk or mawk).
#The notifications:
 #Title:   <hostname> GPU health: GPU NOT RESPONDING | GPU MEMORY COUNTERS ABOVE 0 | GPU MEMORY ERROR (Xid n) | new driver errors
 #Message: the GPU name, the problems, the kernel log lines of the last WINDOW_HOURS with their times, and the current ECC mode.
#Exit status: 0 nothing found, 1 problems or events were found and sent, 2 the notification could not be sent.
#Limits: with ECC off the card cannot detect memory bit flips, so the ECC counters stay N/A and rows are never remapped; only symptoms
#(driver errors, crashes, the GPU dropping out) can be seen. Kernel log lines are read from SYSLOG_FILES; on Unraid those are in RAM and start
#fresh at every reboot, so lines between the last run and a reboot are missed.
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
 #GHM_NVSMI=<command>       Run another nvidia-smi command, for example a script that prints saved nvidia-smi output.
 #GHM_SYSLOG="<files>"      Read other kernel log files (space separated).
 #GHM_GOTIFY_BASE=<url>     Send to another Gotify base URL including the scheme, for example a local mock server.
 #GHM_DRY_RUN=1             Print the notification instead of sending it.
#=================================================================================================================================================

#=================================================================================================================================================
# Variables
#=================================================================================================================================================
#Gotify base URL:
GOTIFY_URL="notify.domain.com"
#Gotify token:
GOTIFY_TOKEN="H4HG0771M"

#Hours between runs; kernel log lines newer than this are reported, so keep it the same as the schedule (8 = "0 */8 * * *",
#24 = once a day, for example "0 7 * * *"):
WINDOW_HOURS=8
#The nvidia-smi command:
NVSMI="${GHM_NVSMI:-nvidia-smi}"
#Kernel log files to search:
SYSLOG_FILES="${GHM_SYSLOG:-/var/log/syslog /var/log/syslog.1}"
#Most kernel log lines shown in one notification:
MAX_LINES=25
#Gotify base URL with scheme (testing override):
GOTIFY_BASE="${GHM_GOTIFY_BASE:-https://${GOTIFY_URL}}"
#Print the notification instead of sending it when set to 1:
DRY_RUN="${GHM_DRY_RUN:-0}"

#Hostname of this computer, shown in the notification title:
HOST_NAME="${HOSTNAME:-$(uname -n)}"
#Xid codes that are about GPU memory (NVIDIA Xid catalog):
MEM_XIDS=" 48 63 64 92 94 95 140 171 172 "
#Kernel log lines worth reporting:
PATTERN='NVRM: Xid|fallen off the bus|RmInitAdapter failed|NVRM: GPU at PCI:.*(lost|fail)'
NOW=$(date +%s)
SINCE=$(( NOW - WINDOW_HOURS * 3600 ))
PROBLEMS=""
EVENTS=""
MEM_HIT=""
TITLE=""
PRIORITY=5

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
Check the NVIDIA driver and the kernel log (dmesg | grep -i nvrm)." 9 || { echo "gpuHealthMonitor: the notification could not be sent to Gotify." >&2; exit 2; }
    exit 1
fi

#=================================================================================================================================================
# 2. Memory error, row remap and retired page counters (lifetime counters kept by the card; N/A while ECC is off)
#=================================================================================================================================================
#Flatten nvidia-smi -q output into "Section/Sub/Key=Value" lines, skipping the bank histogram:
COUNTERS="$($NVSMI -q -d ECC,ROW_REMAPPER,PAGE_RETIREMENT 2>/dev/null | awk '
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
while IFS= read -r kv; do
    [ -z "$kv" ] && continue
    k="${kv%%=*}"; v="${kv#*=}"
    #Only the error, remap and retirement sections count (not "Attached GPUs" and the like):
    case "$k" in "ECC Errors/"*|"Remapped Rows"*|"Retired Pages"*) ;; *) continue;; esac
    if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -gt 0 ]; then PROBLEMS="$PROBLEMS$k: $v
"
    elif [ "$v" = "Yes" ]; then PROBLEMS="$PROBLEMS$k: Yes
"
    fi
done <<< "$COUNTERS"

#=================================================================================================================================================
# 3. Kernel log: NVIDIA driver errors in the last WINDOW_HOURS
#=================================================================================================================================================
#Lines look like "Dec 19 16:59:48 Tower kernel: NVRM: Xid (PCI:0000:01:00): 79, ..." or, with ISO timestamps, "2026-12-19T16:59:48.123-05:00 ...".
#Each line is printed as "YYYY-MM-DD HH:MM:SS <message>" when it is newer than SINCE; a "Dec 31" line read on Jan 1 belongs to last year:
EVENTS="$(for f in $SYSLOG_FILES; do [ -r "$f" ] && grep -hE "$PATTERN" "$f"; done | awk -v now="$NOW" -v since="$SINCE" -v year="$(date +%Y)" '
    BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " "); for (i = 1; i <= 12; i++) mon[m[i]] = i }
    {
        if ($1 ~ /^[0-9][0-9][0-9][0-9]-/) {
            t = substr($1, 1, 19); gsub(/[-T:]/, " ", t); e = mktime(t)
        } else {
            split($3, c, ":"); e = mktime(year " " mon[$1] " " $2 " " c[1] " " c[2] " " c[3])
            if (e > now + 3600) e = mktime((year - 1) " " mon[$1] " " $2 " " c[1] " " c[2] " " c[3])
        }
        k = index($0, "kernel: "); msg = (k ? substr($0, k + 8) : $0)
        if (e >= since) print strftime("%Y-%m-%d %H:%M:%S", e) " " msg
    }' | sort -s -k1,2 | uniq)"
for x in $(printf '%s' "$EVENTS" | grep -oE 'Xid \(PCI:[^)]*\): [0-9]+' | grep -oE '[0-9]+$' | sort -u); do
    case "$MEM_XIDS" in *" $x "*) MEM_HIT="$MEM_HIT $x";; esac
done

#=================================================================================================================================================
# 4. Report (silent when nothing is found; nothing is saved)
#=================================================================================================================================================
[ -z "$PROBLEMS" ] && [ -z "$EVENTS" ] && { echo "gpuHealthMonitor: OK, nothing found ($GPU_LIST)"; exit 0; }
if [ -n "$MEM_HIT" ]; then TITLE="$HOST_NAME GPU health: GPU MEMORY ERROR (Xid$MEM_HIT)"; PRIORITY=9
elif [ -n "$PROBLEMS" ]; then TITLE="$HOST_NAME GPU health: GPU MEMORY COUNTERS ABOVE 0"; PRIORITY=9
else TITLE="$HOST_NAME GPU health: new driver errors"; PRIORITY=7
fi
MESSAGE="$(echo "$GPU_LIST" | head -n1)"
[ -n "$PROBLEMS" ] && MESSAGE="$MESSAGE

Memory error / row remap / retired page counters above 0 (Remapped Rows = rows swapped to spare memory; lifetime values, shown every run):
$PROBLEMS"
[ -n "$EVENTS" ] && MESSAGE="$MESSAGE

Kernel log, last ${WINDOW_HOURS} hours ($(printf '%s\n' "$EVENTS" | grep -c .) lines, first $MAX_LINES shown):
$(printf '%s\n' "$EVENTS" | head -n $MAX_LINES)"
MESSAGE="$MESSAGE

ECC mode: $($NVSMI --query-gpu=ecc.mode.current --format=csv,noheader 2>/dev/null || echo unknown)
Details: nvidia-smi -q -d ECC,ROW_REMAPPER ; grep NVRM /var/log/syslog"
if ! send_gotify "$TITLE" "$MESSAGE" "$PRIORITY"; then
    echo "gpuHealthMonitor: the notification could not be sent to Gotify." >&2
    exit 2
fi
echo "gpuHealthMonitor: findings sent"
exit 1
