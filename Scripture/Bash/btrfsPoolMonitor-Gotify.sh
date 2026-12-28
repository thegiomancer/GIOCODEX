#!/usr/bin/env bash
#=================================================================================================================================================
#btrfsPoolMonitor-Gotify.sh
#=================================================================================================================================================
#This bash script was designed to watch a btrfs pool on Unraid (or any Linux host) and send a Gotify notification, because Unraid notifies about
#the array and parity checks but not about btrfs pool errors, and not at all when a scrub or a balance finishes.
#Every run it checks:
 #Problems, sent on every run for as long as they last:
  #A pool device is missing ("Some devices missing" or a MISSING device in btrfs filesystem show).
  #Device error counters above 0 (btrfs device stats: write, read, flush, corruption and generation errors).
  #The last scrub found errors it could not fix (Uncorrectable or Unverified above 0), or did not finish (aborted or interrupted).
  #The last scrub or the last parity check is older than STALE_DAYS, or there is no record of one.
  #A balance is paused, or a balance ended with an error.
 #Events in the last WINDOW_HOURS, each with the time it happened:
  #A scrub finished, was aborted or was interrupted, with how long it took and what it found and fixed.
  #A balance started, finished, was paused or was canceled (read from the kernel log).
  #BTRFS errors and warnings in the kernel log, for example "csum failed", "parent transid verify failed", "bdev /dev/sdX errs: ... corrupt N"
  #and "read error corrected", counted by kind with the first MAX_LINES lines. These lines cover every btrfs filesystem on the host, not only
  #the pool (for example a docker.img or a btrfs array disk), and count as a problem for that run.
#It is silent when there are no problems and no events, except once a week (added 2026-12-28):
 #The one scheduled run that starts on WEEKLY_DAY between WEEKLY_HOUR:00 and WINDOW_HOURS hours later (with "0 */8 * * *" and the defaults:
 #Tuesday 08:00) sends a "weekly OK" notification when it finds no problems. It says how many BTRFS error lines and balance events the kernel
 #log holds for the last WEEKLY_LOOKBACK_HOURS (already reported when they happened) and how far back that log reaches, plus the status
 #summary. If that run finds problems, the normal ALERT is sent instead. No weekly OK in a week means that run did not happen or could not send.
 #A run by hand inside that slot sends a weekly OK too. Set WEEKLY_DAY="" to turn the weekly OK off.
#The script is designed to be ran as root every WINDOW_HOURS hours, for example from cron or the Unraid User Scripts plugin with the custom
#schedule "0 */8 * * *" for WINDOW_HOURS=8. If the schedule and WINDOW_HOURS differ, events are missed or reported twice. It saves nothing
#between runs, so it can also be ran by hand at any time; a run by hand shows the last WINDOW_HOURS too, so its events show again on the next
#scheduled run. A run that starts a little late or a reboot can repeat or miss a few events; that is accepted to avoid storing any state.
#It needs btrfs-progs, curl, GNU date, grep, sed and an awk with mktime and strftime (gawk or mawk).
#The notifications:
 #Title:   <hostname> Array+Pool Monitoring ALERT (N problem(s)); <events> | <hostname> Array+Pool Monitoring: scrub finished, balance finished
 #         | <hostname> Array+Pool Monitoring: weekly OK[; <events>]
 #Message: the problems, the events of the last WINDOW_HOURS with their times, and a status summary (last scrub, balance, last parity check).
#Exit status: 0 no problems (events or the weekly OK may have been sent), 1 problems were found and sent, 2 the notification could not be sent.
#Limits: kernel log lines are read from SYSLOG_FILES. On Unraid those are in RAM and start fresh at every reboot, so log events between the
#last run and a reboot are missed (the scrub result is not, because btrfs keeps it). The device error counters are lifetime counters: once the
#cause is fixed (for example by a repair scrub that finished with Uncorrectable 0) clear them with "btrfs device stats -z <pool>", or they are
#reported on every run.
#
#Testing options, set as environment variables (not needed for normal use):
 #BPM_SYSLOG="<files>"        Read other kernel log files (space separated).
 #BPM_PARITY_LOG=<file>       Read another parity check history file ("" skips the parity check).
 #BPM_GOTIFY_BASE=<url>       Send to another Gotify base URL including the scheme, for example a local mock server.
 #BPM_DRY_RUN=1               Print the notification instead of sending it.
 #BPM_NOW=<epoch seconds>     Pretend the run starts at this time (for testing the weekly slot).
 #BPM_WEEKLY=1|0              Treat this run as the weekly run (1) or not (0), whatever the time.
 #A fake btrfs command can be tested by putting a folder with an executable named btrfs first in PATH.
#=================================================================================================================================================

#=================================================================================================================================================
# Variables
#=================================================================================================================================================
#Gotify base URL:
GOTIFY_URL="notify.domain.com"
#Gotify token:
GOTIFY_TOKEN="H4HG0771M"

#Mount path of the btrfs pool to watch (on Unraid a pool is mounted at /mnt/<pool name>):
POOL="/mnt/poolnamegoeshere"
#Hours between runs; events newer than this are reported, so keep it the same as the schedule:
WINDOW_HOURS=8
#Alert when the last scrub or the last parity check is older than this many days (182 is about 6 months):
STALE_DAYS=182
#Unraid parity check history; set it to "" on a system without one:
PARITY_LOG="${BPM_PARITY_LOG-/boot/config/parity-checks.log}"
#Kernel log files to search:
SYSLOG_FILES="${BPM_SYSLOG:-/var/log/syslog /var/log/syslog.1}"
#Most kernel log lines shown in one notification:
MAX_LINES=25
#Weekly OK: day of the week (1 Monday ... 7 Sunday, as in date +%u; "" turns it off) and hour (0-23) where its slot starts. The slot is
#WINDOW_HOURS long, so exactly one scheduled run falls in it:
WEEKLY_DAY=2
WEEKLY_HOUR=8
#Hours of kernel log the weekly OK looks back over (168 = 7 days):
WEEKLY_LOOKBACK_HOURS=168

#Gotify base URL with scheme (testing override):
GOTIFY_BASE="${BPM_GOTIFY_BASE:-https://${GOTIFY_URL}}"
#Print the notification instead of sending it when set to 1:
DRY_RUN="${BPM_DRY_RUN:-0}"
#Hostname of this computer, shown in the notification title:
HOST_NAME="${HOSTNAME:-$(uname -n)}"
NOW="${BPM_NOW:-$(date +%s)}"
SINCE=$(( NOW - WINDOW_HOURS * 3600 ))
STALE_SECONDS=$(( STALE_DAYS * 86400 ))
#Is this the weekly run? Seconds since Monday 00:00 now, minus where the slot starts, wrapped to one week, must be under WINDOW_HOURS:
read -r DOW HH MM SS <<< "$(date -d "@$NOW" '+%u %H %M %S')"
WEEKLY=0
if [ -n "$WEEKLY_DAY" ] && [ $(( ( (DOW - 1) * 86400 + 10#$HH * 3600 + 10#$MM * 60 + 10#$SS - (WEEKLY_DAY - 1) * 86400 - WEEKLY_HOUR * 3600 + 604800 ) % 604800 )) -lt $(( WINDOW_HOURS * 3600 )) ]; then
    WEEKLY=1
fi
WEEKLY="${BPM_WEEKLY:-$WEEKLY}"
#The weekly run reads the kernel log further back, for its summary:
LOOK_SINCE=$SINCE
[ "$WEEKLY" = "1" ] && LOOK_SINCE=$(( NOW - WEEKLY_LOOKBACK_HOURS * 3600 ))
PROBLEMS=()
EVENTS=()
EVENT_NAMES=()
STATUS=()

#=================================================================================================================================================
# Functions
#=================================================================================================================================================
#Print an epoch time as "YYYY-MM-DD HH:MM:SS":
fmt() { date -d "@$1" '+%Y-%m-%d %H:%M:%S'; }

#=================================================================================================================================================
# 1. Is the pool readable and are all of its devices present?
#=================================================================================================================================================
SHOW="$(btrfs filesystem show "$POOL" 2>&1)"
RC=$?
if [ $RC -ne 0 ] || ! grep -q 'devid' <<< "$SHOW"; then
    PROBLEMS+=("CANNOT READ POOL ${POOL} (btrfs filesystem show, rc=$RC):
$SHOW")
elif grep -qE 'Some devices missing|MISSING' <<< "$SHOW"; then
    PROBLEMS+=("DEVICE MISSING from ${POOL}:
$(grep -E 'devid|missing' <<< "$SHOW")")
else
    STATUS+=("Devices: $(grep -c 'devid' <<< "$SHOW") present, none missing")
fi

#=================================================================================================================================================
# 2. Device error counters (btrfs device stats -c adds 64 to its exit status when a counter is above 0)
#=================================================================================================================================================
STATS="$(btrfs device stats -c "$POOL" 2>&1)"
RC=$?
if (( RC & 64 )); then
    PROBLEMS+=("DEVICE ERROR COUNTERS above 0 on ${POOL} (lifetime counts; clear them with btrfs device stats -z ${POOL} once the cause is fixed):
$(awk '$NF+0 > 0' <<< "$STATS")")
fi
if (( RC & ~64 )); then
    PROBLEMS+=("Could not read btrfs device stats for ${POOL} (rc=$RC):
$STATS")
elif [ $RC -eq 0 ]; then
    STATUS+=("Device error counters: all 0")
fi

#=================================================================================================================================================
# 3. Last scrub: finished in the window, errors it could not fix, did not finish, overdue
#=================================================================================================================================================
SCRUB="$(btrfs scrub status "$POOL" 2>&1)"
S_START="$(sed -n 's/^Scrub \(started\|resumed\):[[:space:]]*//p' <<< "$SCRUB" | head -n1)"
S_STATE="$(sed -n 's/^Status:[[:space:]]*//p' <<< "$SCRUB" | head -n1)"
S_DURATION="$(sed -n 's/^Duration:[[:space:]]*//p' <<< "$SCRUB" | head -n1)"
S_SUMMARY="$(sed -n 's/^Error summary:[[:space:]]*//p' <<< "$SCRUB" | head -n1)"
S_FIXED="$(sed -n 's/^[[:space:]]*Corrected:[[:space:]]*//p' <<< "$SCRUB" | head -n1)"
S_UNFIXED="$(sed -n 's/^[[:space:]]*Uncorrectable:[[:space:]]*//p' <<< "$SCRUB" | head -n1)"
S_UNVERIFIED="$(sed -n 's/^[[:space:]]*Unverified:[[:space:]]*//p' <<< "$SCRUB" | head -n1)"
S_EPOCH=""
[ -n "$S_START" ] && S_EPOCH=$(date -d "$S_START" +%s 2>/dev/null)
if [ -z "$S_EPOCH" ]; then
    PROBLEMS+=("NO SCRUB HISTORY for ${POOL}: no scrub found. Start one with: btrfs scrub start ${POOL}")
else
    #Duration is H:MM:SS; the 10# keeps 08 and 09 from being read as octal:
    IFS=: read -r H M S <<< "$S_DURATION"
    S_END=$(( S_EPOCH + 10#${H:-0} * 3600 + 10#${M:-0} * 60 + 10#${S:-0} ))
    S_FOUND="errors: ${S_SUMMARY:-unknown}"
    [ -n "$S_UNFIXED" ] && S_FOUND="$S_FOUND (corrected $S_FIXED, uncorrectable $S_UNFIXED, unverified $S_UNVERIFIED)"
    if [ "$S_STATE" = "running" ]; then
        STATUS+=("Scrub: running since $(fmt "$S_EPOCH"), $(sed -n 's/^Bytes scrubbed:[[:space:]]*//p' <<< "$SCRUB") done, ETA $(sed -n 's/^ETA:[[:space:]]*//p' <<< "$SCRUB"), $S_FOUND so far")
    else
        S_LINE="scrub ${S_STATE:-ended} (started $(fmt "$S_EPOCH"), took $S_DURATION), $S_FOUND"
        STATUS+=("Last scrub: ended $(fmt "$S_END"), $S_LINE")
        if [ "$S_END" -ge "$SINCE" ]; then
            EVENTS+=("$(fmt "$S_END") $S_LINE")
            EVENT_NAMES+=("scrub ${S_STATE:-ended}")
        fi
        [ "$S_STATE" != "finished" ] && PROBLEMS+=("LAST SCRUB DID NOT FINISH on ${POOL}: it was ${S_STATE:-unknown} at $(fmt "$S_END"), so part of the pool was not checked. Start a new one with: btrfs scrub start ${POOL}")
        [ $(( NOW - S_END )) -gt $STALE_SECONDS ] && PROBLEMS+=("OVERDUE SCRUB on ${POOL}: the last one ended $(( (NOW - S_END) / 86400 )) days ago ($(fmt "$S_END")), the limit is ${STALE_DAYS} days.")
    fi
    if [ "${S_UNFIXED:-0}" -gt 0 ] || [ "${S_UNVERIFIED:-0}" -gt 0 ]; then
        PROBLEMS+=("SCRUB ERRORS IT COULD NOT FIX on ${POOL}: $S_FOUND. The affected files are named in the kernel log (grep BTRFS /var/log/syslog).")
    fi
fi

#=================================================================================================================================================
# 4. Balance running or paused right now (btrfs balance status: 0 none, 1 running or paused, 2 error)
#=================================================================================================================================================
BAL="$(btrfs balance status "$POOL" 2>&1)"
RC=$?
if [ $RC -eq 0 ]; then
    STATUS+=("Balance: none running")
elif [ $RC -eq 1 ] && grep -q 'is paused' <<< "$BAL"; then
    PROBLEMS+=("BALANCE PAUSED on ${POOL}: $(tr '\n' ' ' <<< "$BAL")- continue it with btrfs balance resume ${POOL} or stop it with btrfs balance cancel ${POOL}")
elif [ $RC -eq 1 ] && grep -q 'is running' <<< "$BAL"; then
    STATUS+=("Balance: $(tr '\n' ' ' <<< "$BAL")")
else
    PROBLEMS+=("Could not read btrfs balance status for ${POOL} (rc=$RC):
$BAL")
fi

#=================================================================================================================================================
# 5. Kernel log: balance events and BTRFS errors and warnings in the last WINDOW_HOURS
#=================================================================================================================================================
#Lines look like "Dec 19 16:59:48 Tower kernel: BTRFS error (device sdb1): ..." or, with ISO timestamps, "2026-12-19T16:59:48.123-05:00 Tower kernel: ...".
#Each line is printed as "YYYY-MM-DD HH:MM:SS BTRFS ..." when it is newer than LOOK_SINCE (SINCE, or 7 days back on the weekly run); a "Dec 31"
#line read on Jan 1 belongs to last year:
KLOG_ALL="$(for f in $SYSLOG_FILES; do [ -r "$f" ] && grep -h 'kernel: BTRFS' "$f"; done | awk -v now="$NOW" -v since="$LOOK_SINCE" -v year="$(date -d "@$NOW" +%Y)" '
    BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " "); for (i = 1; i <= 12; i++) mon[m[i]] = i }
    {
        if ($1 ~ /^[0-9][0-9][0-9][0-9]-/) {
            t = substr($1, 1, 19); gsub(/[-T:]/, " ", t); e = mktime(t)
        } else {
            split($3, c, ":"); e = mktime(year " " mon[$1] " " $2 " " c[1] " " c[2] " " c[3])
            if (e > now + 3600) e = mktime((year - 1) " " mon[$1] " " $2 " " c[1] " " c[2] " " c[3])
        }
        if (e >= since) print strftime("%Y-%m-%d %H:%M:%S", e) " " substr($0, index($0, "BTRFS"))
    }' | sort -s -k1,2)"
#The lines of the last WINDOW_HOURS (the times sort as text):
KLOG="$(awk -v s="$(fmt "$SINCE")" 'substr($0, 1, 19) >= s' <<< "$KLOG_ALL")"

#Balance events (kernel messages "balance: start ...", "balance: resume ...", "balance: paused", "balance: canceled", "balance: ended with status: N"):
while IFS= read -r line; do
    [ -z "$line" ] && continue
    when="${line:0:19}"
    case "$line" in
        *"balance: ended with status: 0"*) EVENTS+=("$when balance finished"); EVENT_NAMES+=("balance finished");;
        *"balance: ended with status:"*)   EVENTS+=("$when balance FAILED (${line##*balance: })"); EVENT_NAMES+=("balance FAILED")
                                           PROBLEMS+=("BALANCE FAILED on this host at $when: ${line#* * }");;
        *"balance: canceled"*)             EVENTS+=("$when balance canceled"); EVENT_NAMES+=("balance canceled");;
        *"balance: paused"*)               EVENTS+=("$when balance paused"); EVENT_NAMES+=("balance paused");;
        *"balance: start"*|*"balance: resume"*) EVENTS+=("$when ${line##*balance: } (balance started)"); EVENT_NAMES+=("balance started");;
    esac
done < <(grep -E 'balance: (start|resume|paused|canceled|ended with status)' <<< "$KLOG")

#Errors and warnings, plus "read error corrected" (an info line, but it means a copy was bad), without the balance lines handled above:
ERRLINES="$(grep -E 'BTRFS (emergency|alert|critical|error|warning)|read error corrected' <<< "$KLOG" | grep -vE 'balance: (start|resume|paused|canceled|ended with status)')"
if [ -n "$ERRLINES" ]; then
    COUNT=$(grep -c . <<< "$ERRLINES")
    KINDS="$(awk '{
        if (/csum failed/) k = "csum failed"; else if (/parent transid verify failed/) k = "parent transid verify failed"
        else if (/errs: wr/) k = "device error counter raised"; else if (/read error corrected/) k = "read error corrected"
        else if (/scrub: fixed up/) k = "scrub fixed up error"; else if (/scrub: unable to fixup/) k = "scrub unable to fix error"
        else if (/open_ctree failed/) k = "open_ctree failed (mount failed)"; else if (/[Ff]orced readonly|read-only/) k = "filesystem forced read-only"
        else k = "other"
        n[k]++ } END { for (k in n) print "  " k ": " n[k] }' <<< "$ERRLINES" | sort)"
    PROBLEMS+=("BTRFS KERNEL ERRORS in the last ${WINDOW_HOURS} hours: $COUNT lines from ${ERRLINES:0:19} to $(tail -n1 <<< "$ERRLINES" | cut -c1-19), by kind:
$KINDS
First $MAX_LINES lines:
$(head -n "$MAX_LINES" <<< "$ERRLINES")")
fi

#=================================================================================================================================================
# 6. Last parity check (newest line of the Unraid history; field 1 is the completion date "YYYY Mon D HH:MM:SS")
#=================================================================================================================================================
if [ -n "$PARITY_LOG" ]; then
    P_EPOCH=""
    if [ -r "$PARITY_LOG" ]; then
        LAST="$(grep -v '^[[:space:]]*$' "$PARITY_LOG" | tail -n1)"
        #GNU date cannot read "YYYY Mon D HH:MM:SS", so it is reordered to "Mon D HH:MM:SS YYYY":
        read -r Y MON D T <<< "${LAST%%|*}"
        [ -n "$LAST" ] && P_EPOCH=$(date -d "$MON $D $T $Y" +%s 2>/dev/null)
    fi
    if [ -n "$P_EPOCH" ]; then
        STATUS+=("Last parity check: $(fmt "$P_EPOCH"), $(( (NOW - P_EPOCH) / 86400 )) days ago")
        [ $(( NOW - P_EPOCH )) -gt $STALE_SECONDS ] && PROBLEMS+=("OVERDUE PARITY CHECK: the last one finished $(( (NOW - P_EPOCH) / 86400 )) days ago ($(fmt "$P_EPOCH")), the limit is ${STALE_DAYS} days.")
    else
        PROBLEMS+=("NO PARITY CHECK HISTORY found in ${PARITY_LOG}.")
    fi
fi

#=================================================================================================================================================
# 7. Report (silent when there are no problems and no events, except the weekly OK)
#=================================================================================================================================================
[ ${#PROBLEMS[@]} -eq 0 ] && [ ${#EVENTS[@]} -eq 0 ] && [ "$WEEKLY" != "1" ] && exit 0

NAMES="$(printf '%s\n' "${EVENT_NAMES[@]}" | awk 'NF && !seen[$0]++' | paste -sd, - | sed 's/,/, /g')"
if [ ${#PROBLEMS[@]} -gt 0 ]; then
    TITLE="$HOST_NAME Array+Pool Monitoring ALERT (${#PROBLEMS[@]} problem(s))${NAMES:+; $NAMES}"
elif [ "$WEEKLY" = "1" ]; then
    TITLE="$HOST_NAME Array+Pool Monitoring: weekly OK${NAMES:+; $NAMES}"
else
    TITLE="$HOST_NAME Array+Pool Monitoring: $NAMES"
fi
MESSAGE="Pool: $POOL"
[ ${#PROBLEMS[@]} -gt 0 ] && MESSAGE+=$'\n\n'"PROBLEMS:"$'\n'"$(printf -- '- %s\n' "${PROBLEMS[@]}")"
[ ${#EVENTS[@]} -gt 0 ] && MESSAGE+=$'\n\n'"In the last ${WINDOW_HOURS} hours:"$'\n'"$(printf -- '- %s\n' "${EVENTS[@]}" | sort)"
if [ ${#PROBLEMS[@]} -eq 0 ] && [ "$WEEKLY" = "1" ]; then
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
    elif [ "$LOG_START" -gt "$LOOK_SINCE" ]; then REACH="the log only reaches back to $(fmt "$LOG_START")"
    else REACH="the log covers all of it"
    fi
    W_ERR=$(grep -E 'BTRFS (emergency|alert|critical|error|warning)|read error corrected' <<< "$KLOG_ALL" | grep -cvE 'balance: (start|resume|paused|canceled|ended with status)')
    W_BAL=$(grep -cE 'balance: (start|resume|paused|canceled|ended with status)' <<< "$KLOG_ALL")
    MESSAGE+=$'\n\n'"Weekly check: no problems found now."$'\n'"Kernel log, last ${WEEKLY_LOOKBACK_HOURS} hours ($REACH): $W_ERR BTRFS error/warning lines, $W_BAL balance messages. Any of these were reported by the run that saw them."
fi
MESSAGE+=$'\n\n'"Status at $(fmt "$NOW"):"$'\n'"$(printf -- '- %s\n' "${STATUS[@]}")"

if [ "$DRY_RUN" = "1" ]; then
    printf 'DRY RUN notification\nTitle: %s\n%s\n' "$TITLE" "$MESSAGE"
#--form-string sends log text literally (an @ or < in a log line is never read as a file):
elif ! curl -X POST -fs -o /dev/null --retry 1 -m 20 "${GOTIFY_BASE}/message?token=${GOTIFY_TOKEN}" \
        --form-string "title=$TITLE" --form-string "message=$MESSAGE"; then
    echo "btrfsPoolMonitor: the notification could not be sent to Gotify: $TITLE" >&2
    exit 2
fi
[ ${#PROBLEMS[@]} -gt 0 ] && exit 1
exit 0
