#!/usr/bin/env bash
#=================================================================================================================================================
#gpuHealthMonitor-Gotify.sh
#=================================================================================================================================================
#This bash script was designed to watch an NVIDIA or AMD GPU on Linux (for example in an Unraid server) for hardware and driver trouble and send
#a Gotify notification so manual review of logs would not be needed. GPUs have no smartctl, so it checks the next best things. It finds the
#GPUs itself on the PCI bus (GPU_VENDOR="auto"), so the same script keeps working when an NVIDIA card is swapped for an AMD one or back.
#Every run it checks:
 #Problems, sent on every run for as long as they last:
  #No NVIDIA or AMD GPU on the PCI bus, or a GPU that no longer answers there (its PCI vendor ID reads ffff: fallen off the bus, no power).
  #NVIDIA: the driver does not answer (nvidia-smi -L fails or lists no GPU).
  #NVIDIA: an ECC error, Remapped Rows (memory rows swapped to spare rows) or Retired Pages counter above 0, or a Pending, Failure, Threshold
  #Exceeded or Repair Pending flag set to Yes. These are lifetime counters kept by the card, so they are read fresh every run.
  #AMD: the GPU is not using the amdgpu driver, or the driver is loaded but does not report the GPU's memory (it failed to start).
  #AMD: a RAS error counter above 0 (ue uncorrectable, ce corrected, de deferred; counted since the driver loaded) or VRAM pages retired as
  #bad (kept on the card). These only exist when the driver offers RAS (ECC) for the card; otherwise the status says so.
 #Events in the last WINDOW_HOURS, each with the time it happened:
  #NVIDIA driver error lines in the kernel log ("NVRM: Xid ...", "fallen off the bus", "RmInitAdapter failed"), first MAX_LINES lines.
  #Memory related Xid codes put "GPU MEMORY ERROR" in the title: 48 double bit ECC error, 63 a memory row was swapped to a spare row,
  #64 that swap failed, 92 high single bit ECC error rate, 94/95 contained/uncontained memory error, 140 ECC unrecovered error,
  #171/172 DRAM/SRAM detail.
  #amdgpu error lines in the kernel log: ring timeouts (a GPU job hung), GPU and ring resets, "device wedged", page faults, hardware
  #(RAS) errors, bad pages, poison, init/probe/firmware failures and other "*ERROR*" lines. Memory related ones ("umc block", bad pages,
  #poison, "Uncorrectable error detected in UMC") put "GPU MEMORY ERROR (amdgpu RAS)" in the title. The strings were checked against the
  #Linux 6.18 amdgpu source (Unraid 7.3 uses the 6.18 kernel line). A line that turns out to be harmless can be left out with IGNORE_PATTERN.
#It is silent when there are no problems and no events, except once a week (added 2026-12-28):
 #The one scheduled run that starts on WEEKLY_DAY between WEEKLY_HOUR:00 and WINDOW_HOURS hours later (with "0 */8 * * *" and the defaults:
 #Tuesday 08:00) sends a "weekly OK" notification when it finds nothing. It lists the GPUs and their status and says how many GPU driver
 #error lines the kernel log holds for the last WEEKLY_LOOKBACK_HOURS (already reported when they happened) and how far back that log
 #reaches. If that run finds something, the normal notification is sent instead. No weekly OK in a week means that run did not happen or
 #could not send. A run by hand inside that slot sends a weekly OK too. Set WEEKLY_DAY="" to turn the weekly OK off.
#The script is designed to be ran as root every WINDOW_HOURS hours, for example from cron or the Unraid User Scripts plugin with the custom
#schedule "0 */8 * * *" for WINDOW_HOURS=8 (the same as btrfsPoolMonitor-Gotify). Once a day also works: set WINDOW_HOURS=24 and the
#schedule "0 7 * * *" (or any fixed daily time). If the schedule and WINDOW_HOURS differ, events are missed or reported twice. It saves nothing between runs, so it can also be ran by hand at any time; a run by hand shows the last WINDOW_HOURS too,
#so its events show again on the next scheduled run. A run that starts a little late or a reboot can repeat or miss a few events, and a
#notification that cannot be sent is not sent again; that is accepted to avoid storing any state.
#It needs curl, GNU date, grep, sed, od and an awk with mktime and strftime (gawk or mawk); nvidia-smi (NVIDIA driver) for an NVIDIA card; for
#an AMD card only the amdgpu kernel driver (no ROCm tools); lspci for the AMD card's name (optional).
#The notifications:
 #Title:   <hostname> GPU health: GPU NOT RESPONDING | GPU MEMORY ERROR (Xid n / amdgpu RAS) | GPU MEMORY COUNTERS ABOVE 0 | new driver errors
 #         | weekly OK
 #Message: the GPUs, the problems, the kernel log lines of the last WINDOW_HOURS with their times, and each GPU's status (ECC mode, memory).
#Exit status: 0 nothing found (the weekly OK may have been sent), 1 problems or events were found and sent, 2 the notification could not be sent.
#Limits: with ECC off the card cannot detect memory bit flips, so the ECC counters stay N/A and rows are never remapped; only symptoms
#(driver errors, crashes, the GPU dropping out) can be seen. Kernel log lines are read from SYSLOG_FILES; on Unraid those are in RAM and start
#fresh at every reboot, so lines between the last run and a reboot are missed. An AMD processor's built-in graphics is an AMD GPU too and is
#watched as well (set GPU_VENDOR="nvidia" or turn it off in the BIOS if that is not wanted).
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
 #GHM_PCI_DIR=<folder>      Read PCI devices from another folder instead of /sys/bus/pci/devices (a fake sysfs).
 #GHM_LSPCI=<command>       Run another lspci command.
 #GHM_NOW=<epoch seconds>   Pretend the run starts at this time (for testing the weekly slot).
 #GHM_WEEKLY=1|0            Treat this run as the weekly run (1) or not (0), whatever the time.
#=================================================================================================================================================

#=================================================================================================================================================
# Variables
#=================================================================================================================================================
#Gotify base URL:
GOTIFY_URL="notify.domain.com"
#Gotify token:
GOTIFY_TOKEN="H4HG0771M"

#Which GPUs to watch: "auto" (every NVIDIA and AMD GPU found on the PCI bus), "nvidia" or "amd":
GPU_VENDOR="auto"
#Hours between runs; kernel log lines newer than this are reported, so keep it the same as the schedule (8 = "0 */8 * * *",
#24 = once a day, for example "0 7 * * *"):
WINDOW_HOURS=8
#Weekly OK: day of the week (1 Monday ... 7 Sunday, as in date +%u; "" turns it off) and hour (0-23) where its slot starts. The slot is
#WINDOW_HOURS long, so exactly one scheduled run falls in it:
WEEKLY_DAY=2
WEEKLY_HOUR=8
#Hours of kernel log the weekly OK looks back over (168 = 7 days):
WEEKLY_LOOKBACK_HOURS=168
#The nvidia-smi command:
NVSMI="${GHM_NVSMI:-nvidia-smi}"
#Kernel log files to search:
SYSLOG_FILES="${GHM_SYSLOG:-/var/log/syslog /var/log/syslog.1}"
#Kernel log lines to leave out (extended regular expression, "" leaves out nothing), for a line that turns out to be harmless:
IGNORE_PATTERN=""
#Most kernel log lines shown in one notification:
MAX_LINES=25
#Gotify base URL with scheme (testing override):
GOTIFY_BASE="${GHM_GOTIFY_BASE:-https://${GOTIFY_URL}}"
#Print the notification instead of sending it when set to 1:
DRY_RUN="${GHM_DRY_RUN:-0}"
#Where the PCI devices are listed, and the lspci command:
PCI_DIR="${GHM_PCI_DIR:-/sys/bus/pci/devices}"
LSPCI="${GHM_LSPCI:-lspci}"

#Hostname of this computer, shown in the notification title:
HOST_NAME="${HOSTNAME:-$(uname -n)}"
#Xid codes that are about GPU memory (NVIDIA Xid catalog):
MEM_XIDS=" 48 63 64 92 94 95 140 171 172 "
#Kernel log lines worth reporting, NVIDIA and AMD (amdgpu messages in Linux 6.18: amdgpu_job.c, amdgpu_device.c, amdgpu_ras.c, gmc_v12_0.c,
#amdgpu_ras_eeprom.c, drm_drv.c):
NV_PATTERN='NVRM: Xid|fallen off the bus|RmInitAdapter failed|NVRM: GPU at PCI:.*(lost|fail)'
AMD_PATTERN='amdgpu.*(ring [^ ]+ timeout|GPU reset|GPU [Rr]ecovery|[Rr]ing [^ ]+ reset|device wedged|page fault|hardware errors detected|[Uu]ncorrectable error|bad page|[Pp]oison|init failed|probe.*failed|Direct firmware load.*failed|\*ERROR\*)'
#amdgpu lines that are about GPU memory:
AMD_MEM_PATTERN='umc block|bad page|[Pp]oison|Uncorrectable error detected in UMC'
NOW="${GHM_NOW:-$(date +%s)}"
SINCE=$(( NOW - WINDOW_HOURS * 3600 ))
#Is this the weekly run? Seconds since Monday 00:00 now, minus where the slot starts, wrapped to one week, must be under WINDOW_HOURS:
read -r DOW HH MM SS <<< "$(date -d "@$NOW" '+%u %H %M %S')"
WEEKLY=0
if [ -n "$WEEKLY_DAY" ] && [ $(( ( (DOW - 1) * 86400 + 10#$HH * 3600 + 10#$MM * 60 + 10#$SS - (WEEKLY_DAY - 1) * 86400 - WEEKLY_HOUR * 3600 + 604800 ) % 604800 )) -lt $(( WINDOW_HOURS * 3600 )) ]; then
    WEEKLY=1
fi
WEEKLY="${GHM_WEEKLY:-$WEEKLY}"
#The weekly run reads the kernel log further back, for its summary:
LOOK_SINCE=$SINCE
[ "$WEEKLY" = "1" ] && LOOK_SINCE=$(( NOW - WEEKLY_LOOKBACK_HOURS * 3600 ))
NV_DEVS=""
AMD_DEVS=""
GPU_NAMES=""
DOWN=""
PROBLEMS=""
STATUS=""
DETAILS=""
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
# 1. Which GPUs are there, and do they answer on the PCI bus? (display devices are PCI class 0x03xxxx; vendor 0x10de NVIDIA, 0x1002 AMD)
#=================================================================================================================================================
for d in "$PCI_DIR"/*; do
    case "$(cat "$d/class" 2>/dev/null)" in 0x03*) ;; *) continue;; esac
    case "$(cat "$d/vendor" 2>/dev/null)" in
        0x10de) [ "$GPU_VENDOR" != "amd" ] && NV_DEVS="$NV_DEVS ${d##*/}";;
        0x1002) [ "$GPU_VENDOR" != "nvidia" ] && AMD_DEVS="$AMD_DEVS ${d##*/}";;
    esac
done
case "$GPU_VENDOR" in nvidia) WANT="NVIDIA";; amd) WANT="AMD";; *) WANT="NVIDIA or AMD";; esac
[ -z "$NV_DEVS$AMD_DEVS" ] && DOWN="${DOWN}No $WANT GPU found on the PCI bus ($PCI_DIR): it was removed, has fallen off the bus or has no power.
"
#Reading the PCI config space asks the card itself (sysfs wakes it first if it sleeps); a card that is gone answers ffff:
for a in $NV_DEVS $AMD_DEVS; do
    id="$(od -An -tx2 -N2 "$PCI_DIR/$a/config" 2>/dev/null | tr -d ' \n')"
    want="$(sed 's/^0x//' "$PCI_DIR/$a/vendor")"
    [ "$id" != "$want" ] && DOWN="${DOWN}GPU at PCI $a does not answer on the PCI bus (vendor ID read: ${id:-nothing}, expected $want): it has fallen off the bus or lost power.
"
done

#=================================================================================================================================================
# 2. NVIDIA: is the driver answering, and the memory error, row remap and retired page counters (lifetime counters; N/A while ECC is off)
#=================================================================================================================================================
if [ -n "$NV_DEVS" ]; then
    GPU_LIST="$($NVSMI -L 2>&1)"
    if [ $? -ne 0 ] || ! echo "$GPU_LIST" | grep -q '^GPU '; then
        GPU_NAMES="${GPU_NAMES}NVIDIA GPU at PCI$NV_DEVS
"
        DOWN="${DOWN}nvidia-smi -L failed or listed no GPU:
$GPU_LIST
Check the NVIDIA driver and the kernel log (dmesg | grep -i nvrm).
"
    else
        GPU_NAMES="$GPU_NAMES$(echo "$GPU_LIST" | head -n1)
"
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
        NVQ="$($NVSMI --query-gpu=index,name,pci.bus_id,driver_version,memory.total,temperature.gpu,ecc.mode.current --format=csv,noheader 2>/dev/null)" || NVQ=""
        [ -z "$NVQ" ] && NVQ="unknown; ECC mode: $($NVSMI --query-gpu=ecc.mode.current --format=csv,noheader 2>/dev/null || echo unknown)"
        STATUS="${STATUS}NVIDIA (index, name, PCI, driver, memory, temperature, ECC mode): $NVQ
"
    fi
    DETAILS="${DETAILS}NVIDIA details: nvidia-smi -q -d ECC,ROW_REMAPPER ; grep NVRM /var/log/syslog
"
fi

#=================================================================================================================================================
# 3. AMD: is the amdgpu driver running the GPU, and its RAS error counters and bad pages (only when the driver offers RAS for the card)
#=================================================================================================================================================
for a in $AMD_DEVS; do
    d="$PCI_DIR/$a"
    NAME="$($LSPCI -s "$a" 2>/dev/null | head -n1 | sed 's/^[^ ]* [^:]*: //')"
    [ -z "$NAME" ] && NAME="AMD GPU $(cat "$d/device" 2>/dev/null)"
    GPU_NAMES="${GPU_NAMES}AMD $NAME (PCI $a)
"
    DRV="$(readlink "$d/driver" 2>/dev/null)"; DRV="${DRV##*/}"
    if [ "$DRV" != "amdgpu" ]; then
        DOWN="${DOWN}AMD GPU at PCI $a is not using the amdgpu driver (driver: ${DRV:-none}). Check the kernel log (dmesg | grep -i amdgpu).
"
        continue
    fi
    VRAM="$(cat "$d/mem_info_vram_total" 2>/dev/null)"
    if ! [[ "$VRAM" =~ ^[0-9]+$ ]] || [ "$VRAM" -eq 0 ]; then
        DOWN="${DOWN}AMD GPU at PCI $a: the amdgpu driver is loaded but does not report the GPU's memory (mem_info_vram_total: ${VRAM:-missing}), so it did not start. Check dmesg | grep -i amdgpu.
"
        continue
    fi
    RAS="RAS (ECC) error counters: not offered by the driver for this card (ECC off or not supported)"
    if [ -d "$d/ras" ]; then
        RAS="RAS (ECC) error counters: all 0"
        #Each <block>_err_count file reads "ue: N", "ce: N" and for umc also "de: N" (amdgpu_ras.c):
        for f in "$d"/ras/*_err_count; do
            [ -r "$f" ] || continue
            blk="${f##*/}"
            while read -r k v; do
                [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -gt 0 ] && PROBLEMS="${PROBLEMS}AMD $a ras/$blk ${k%:}: $v
"
            done < "$f"
        done
        #One line per retired VRAM page, "pfn : size : R|P|F" (R reserved, P pending, F could not be reserved):
        if [ -r "$d/ras/gpu_vram_bad_pages" ]; then
            BAD=$(grep -c ' : ' "$d/ras/gpu_vram_bad_pages")
            [ "$BAD" -gt 0 ] && PROBLEMS="${PROBLEMS}AMD $a ras/gpu_vram_bad_pages: $BAD VRAM pages retired as bad ($(grep -c ': F' "$d/ras/gpu_vram_bad_pages") could not be reserved)
"
        fi
        grep -q "^AMD $a " <<< "$PROBLEMS" && RAS="RAS (ECC) error counters: see above"
    fi
    STATUS="${STATUS}AMD $a: $NAME, driver amdgpu, VRAM $(( VRAM / 1048576 )) MiB, power $(cat "$d/power/runtime_status" 2>/dev/null || echo unknown), $RAS
"
    DETAILS="${DETAILS}AMD details: dmesg | grep -i amdgpu ; ls /sys/bus/pci/devices/$a/ras
"
done

#=================================================================================================================================================
# 4. Kernel log: GPU driver errors in the last WINDOW_HOURS (and the last WEEKLY_LOOKBACK_HOURS on the weekly run)
#=================================================================================================================================================
#Search the patterns of the vendors found (both when none was found):
PATTERN=""
[ -n "$NV_DEVS" ] && PATTERN="$NV_PATTERN"
[ -n "$AMD_DEVS" ] && PATTERN="${PATTERN:+$PATTERN|}$AMD_PATTERN"
if [ -z "$PATTERN" ]; then
    case "$GPU_VENDOR" in nvidia) PATTERN="$NV_PATTERN";; amd) PATTERN="$AMD_PATTERN";; *) PATTERN="$NV_PATTERN|$AMD_PATTERN";; esac
fi
#Lines look like "Dec 19 16:59:48 Tower kernel: NVRM: Xid (PCI:0000:01:00): 79, ..." or, with ISO timestamps, "2026-12-19T16:59:48.123-05:00 ...".
#Each line is printed as "YYYY-MM-DD HH:MM:SS <message>" when it is newer than LOOK_SINCE; a "Dec 31" line read on Jan 1 belongs to last year:
EVENTS_ALL="$(for f in $SYSLOG_FILES; do [ -r "$f" ] && grep -hE "$PATTERN" "$f"; done | if [ -n "$IGNORE_PATTERN" ]; then grep -vE "$IGNORE_PATTERN"; else cat; fi | awk -v now="$NOW" -v since="$LOOK_SINCE" -v year="$(date -d "@$NOW" +%Y)" '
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
#The lines of the last WINDOW_HOURS (the times sort as text):
EVENTS="$(awk -v s="$(date -d "@$SINCE" '+%Y-%m-%d %H:%M:%S')" 'substr($0, 1, 19) >= s' <<< "$EVENTS_ALL")"
for x in $(printf '%s' "$EVENTS" | grep -oE 'Xid \(PCI:[^)]*\): [0-9]+' | grep -oE '[0-9]+$' | sort -u); do
    case "$MEM_XIDS" in *" $x "*) MEM_HIT="$MEM_HIT $x";; esac
done
[ -n "$MEM_HIT" ] && MEM_HIT="Xid$MEM_HIT"
grep -E "$AMD_PATTERN" <<< "$EVENTS" | grep -qE "$AMD_MEM_PATTERN" && MEM_HIT="${MEM_HIT:+$MEM_HIT; }amdgpu RAS"

#=================================================================================================================================================
# 5. Report (silent when nothing is found, except the weekly OK; nothing is saved)
#=================================================================================================================================================
GPU_NAMES="$(printf '%s' "$GPU_NAMES" | sed '/^$/d')"
GPU_NAMES="${GPU_NAMES:-No $WANT GPU found}"
STATUS_TEXT="Status:
${STATUS:-no GPU status could be read}
${DETAILS}"
if [ -z "$DOWN" ] && [ -z "$PROBLEMS" ] && [ -z "$EVENTS" ]; then
    if [ "$WEEKLY" != "1" ]; then
        echo "gpuHealthMonitor: OK, nothing found ($(echo "$GPU_NAMES" | paste -sd ';' -))"
        exit 0
    fi
    #How far back the kernel log reaches (its oldest line; on Unraid the log starts at boot):
    LOG_START=""
    for f in $SYSLOG_FILES; do
        [ -r "$f" ] || continue
        first="$(head -n1 "$f")"
        [ -n "$first" ] || continue
        if [[ "$first" =~ ^[0-9]{4}- ]]; then t="${first:0:19}"; else t="${first:0:15}"; fi
        e=$(date -d "$t" +%s 2>/dev/null) || continue
        [ "$e" -gt $(( NOW + 3600 )) ] && e=$(date -d "$t last year" +%s)
        [ -z "$LOG_START" ] || [ "$e" -lt "$LOG_START" ] && LOG_START=$e
    done
    if [ -z "$LOG_START" ]; then REACH="no kernel log lines found in ${SYSLOG_FILES}"
    elif [ "$LOG_START" -gt "$LOOK_SINCE" ]; then REACH="the log only reaches back to $(date -d "@$LOG_START" '+%Y-%m-%d %H:%M:%S')"
    else REACH="the log covers all of it"
    fi
    MESSAGE="$GPU_NAMES

Weekly check: no problems found now.
Kernel log, last ${WEEKLY_LOOKBACK_HOURS} hours ($REACH): $(printf '%s\n' "$EVENTS_ALL" | grep -c .) GPU driver error lines. Any of these were reported by the run that saw them.

$STATUS_TEXT"
    if ! send_gotify "$HOST_NAME GPU health: weekly OK" "$MESSAGE" "$PRIORITY"; then
        echo "gpuHealthMonitor: the notification could not be sent to Gotify." >&2
        exit 2
    fi
    echo "gpuHealthMonitor: OK, nothing found, weekly OK sent ($(echo "$GPU_NAMES" | paste -sd ';' -))"
    exit 0
fi
if [ -n "$DOWN" ]; then TITLE="$HOST_NAME GPU health: GPU NOT RESPONDING"; PRIORITY=9
elif [ -n "$MEM_HIT" ]; then TITLE="$HOST_NAME GPU health: GPU MEMORY ERROR ($MEM_HIT)"; PRIORITY=9
elif [ -n "$PROBLEMS" ]; then TITLE="$HOST_NAME GPU health: GPU MEMORY COUNTERS ABOVE 0"; PRIORITY=9
else TITLE="$HOST_NAME GPU health: new driver errors"; PRIORITY=7
fi
MESSAGE="$GPU_NAMES"
[ -n "$DOWN" ] && MESSAGE="$MESSAGE

GPU NOT RESPONDING:
$DOWN"
[ -n "$PROBLEMS" ] && MESSAGE="$MESSAGE

Memory error / row remap / retired page counters above 0 (Remapped Rows = rows swapped to spare memory; NVIDIA counters and AMD bad pages
are lifetime values, AMD RAS counters count since the driver loaded; shown every run):
$PROBLEMS"
[ -n "$EVENTS" ] && MESSAGE="$MESSAGE

Kernel log, last ${WINDOW_HOURS} hours ($(printf '%s\n' "$EVENTS" | grep -c .) lines, first $MAX_LINES shown):
$(printf '%s\n' "$EVENTS" | head -n $MAX_LINES)"
MESSAGE="$MESSAGE

$STATUS_TEXT"
if ! send_gotify "$TITLE" "$MESSAGE" "$PRIORITY"; then
    echo "gpuHealthMonitor: the notification could not be sent to Gotify." >&2
    exit 2
fi
echo "gpuHealthMonitor: findings sent"
exit 1
