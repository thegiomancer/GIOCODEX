#!/usr/bin/env bash
#=================================================================================================================================================
#HighSustCPUAlert-Gotify.sh
#=================================================================================================================================================
#This bash script was designed to send a Gotify notification when a Linux host's CPU stays busy for several minutes in a row, and one more
#notification when it is back to normal. It was written for a small cloud VM (a Google Cloud e2-micro) whose websites slow down or stop
#answering when PHP workers keep the CPU maxed out, so that the cause can be looked at while it is still happening.
#Every run it reads the CPU counters in /proc/stat and works out how busy the CPU was since the previous run:
 #Busy is user + nice + system + irq + softirq + steal time; idle is idle + iowait.
 #Steal time counts as busy, because on a shared-core VM the host throttles the guest, which is exactly when everything slows down.
#The rules:
 #BUSY_MINUTES runs in a row at or above BUSY_PCT send an alert with the load, the available memory, the swap in use and the top 5 processes.
 #While it stays busy the alert is repeated at most every REPEAT_MIN minutes.
 #The first run below BUSY_PCT after an alert sends one "back to normal" notification.
#The script is designed to be ran as root once a minute, for example from a systemd timer (see the example units below) or from cron with
#"* * * * * root /srv/scripts/HighSustCPUAlert-Gotify.sh". It keeps its counters and alert state in STATE_DIR between runs; the first run only
#records a starting point. Keep it root-only (chmod 700), because the Gotify token is inside.
#It needs bash, curl, coreutils, procps (ps, free) and logger. The token is sent in a request header read from a pipe, so it does not show in
#the process list. Each alert is also written to the system log with the tag HighSustCPUAlert.
#The notifications:
 #Title:   <hostname>: CPU busy N% for M min (priority 8) | <hostname>: CPU back to normal (N%) (priority 4)
 #Message: the rule that fired, load averages, memory and swap, and the top 5 processes by CPU.
#Exit status: 0 nothing to send, 1 a notification was sent, 2 the notification could not be sent.
#Example systemd units (every minute):
 #/etc/systemd/system/highsustcpualert.service: [Service] Type=oneshot, ExecStart=/srv/scripts/HighSustCPUAlert-Gotify.sh,
  #SuccessExitStatus=1 (exit 1 means an alert was sent, not a failure), Nice=19
 #/etc/systemd/system/highsustcpualert.timer:   [Timer] OnBootSec=2min, OnUnitActiveSec=1min, AccuracySec=5s; [Install] WantedBy=timers.target
#
#Testing options, set as environment variables (not needed for normal use):
 #HSCA_BUSY_PCT=<n>, HSCA_BUSY_MINUTES=<n>   Use other limits, for example HSCA_BUSY_PCT=0 HSCA_BUSY_MINUTES=1 to alert on the second run.
 #HSCA_STATE_DIR=<folder>                    Keep the state somewhere else (a test folder).
 #HSCA_PROC_STAT=<file>                      Read fake CPU counters instead of /proc/stat.
 #HSCA_GOTIFY_BASE=<url>                     Send to another Gotify base URL including the scheme, for example a local mock server.
 #HSCA_DRY_RUN=1                             Print the notification instead of sending it.
  #A dry run works on a copy of the state in /tmp/highsustcpualert-dryrun (unless HSCA_STATE_DIR is set), so it never changes the real state.
#=================================================================================================================================================

#=================================================================================================================================================
# Variables
#=================================================================================================================================================
BASEURL='notify.domain.com'
TOKEN='H4HG0771M'
BUSY_PCT="${HSCA_BUSY_PCT:-90}"
BUSY_MINUTES="${HSCA_BUSY_MINUTES:-5}"
REPEAT_MIN=30
STATE_DIR="${HSCA_STATE_DIR:-/var/lib/highsustcpualert}"
PROC_STAT="${HSCA_PROC_STAT:-/proc/stat}"
GOTIFY_BASE="${HSCA_GOTIFY_BASE:-https://${BASEURL}}"
DRY_RUN="${HSCA_DRY_RUN:-0}"
HOST=$(hostname)
#A dry run works on a copy of the state, so it can never change what the next real run sends
if [ "$DRY_RUN" = "1" ] && [ -z "${HSCA_STATE_DIR}" ]; then
    rm -rf "/tmp/highsustcpualert-dryrun"; cp -a "$STATE_DIR" "/tmp/highsustcpualert-dryrun" 2>/dev/null || mkdir -p "/tmp/highsustcpualert-dryrun"; STATE_DIR="/tmp/highsustcpualert-dryrun"
fi

#=================================================================================================================================================
# Measure the CPU since the last run
#=================================================================================================================================================
mkdir -p "$STATE_DIR" || exit 2
#Busy = user+nice+system+irq+softirq+steal, idle = idle+iowait
read -r _ US NI SY ID WA HI SI ST _ < "$PROC_STAT"
NOW_BUSY=$((US + NI + SY + HI + SI + ST)); NOW_IDLE=$((ID + WA))
PREV=$(cat "$STATE_DIR/last" 2>/dev/null)
echo "$NOW_BUSY $NOW_IDLE" > "$STATE_DIR/last"
#First run, or nothing measured: only record the starting point
[ -n "$PREV" ] || exit 0
read -r PREV_BUSY PREV_IDLE <<< "$PREV"
D_BUSY=$((NOW_BUSY - PREV_BUSY)); D_IDLE=$((NOW_IDLE - PREV_IDLE))
[ $((D_BUSY + D_IDLE)) -gt 0 ] || exit 0
PCT=$((100 * D_BUSY / (D_BUSY + D_IDLE)))

#=================================================================================================================================================
# Decide what to send (state is updated before the network call)
#=================================================================================================================================================
STREAK=$(cat "$STATE_DIR/streak" 2>/dev/null || echo 0)
ALERTED=$(cat "$STATE_DIR/alerted" 2>/dev/null || echo 0)
NOW=$(date +%s)
if [ "$PCT" -ge "$BUSY_PCT" ]; then
    STREAK=$((STREAK + 1)); echo "$STREAK" > "$STATE_DIR/streak"
    [ "$STREAK" -ge "$BUSY_MINUTES" ] || exit 0
    [ $((NOW - ALERTED)) -ge $((REPEAT_MIN * 60)) ] || exit 0
    [ "$ALERTED" -gt 0 ] || echo "$NOW" > "$STATE_DIR/started"
    echo "$NOW" > "$STATE_DIR/alerted"
    TITLE="${HOST}: CPU busy ${PCT}% for ${STREAK} min"
    PRIORITY=8
    MESSAGE="CPU at or above ${BUSY_PCT}% for ${STREAK} minutes in a row (last minute: ${PCT}%).
Load: $(cut -d' ' -f1-3 /proc/loadavg)
Memory: $(free -m | awk '/^Mem:/{a=$7} /^Swap:/{s=$3} END{print a " MB available, " s " MB swap used"}')
Top processes (CPU%):
$(ps -eo pcpu=,comm= --sort=-pcpu | head -n 5)"
else
    echo 0 > "$STATE_DIR/streak"
    [ "$ALERTED" -gt 0 ] || exit 0
    STARTED=$(cat "$STATE_DIR/started" 2>/dev/null || echo "$ALERTED")
    echo 0 > "$STATE_DIR/alerted"
    TITLE="${HOST}: CPU back to normal (${PCT}%)"
    PRIORITY=4
    MESSAGE="CPU dropped below ${BUSY_PCT}% after about $(( (NOW - STARTED) / 60 + BUSY_MINUTES )) minutes busy."
fi

#=================================================================================================================================================
# Send
#=================================================================================================================================================
logger -t HighSustCPUAlert "$TITLE"
if [ "$DRY_RUN" = "1" ]; then
    printf 'DRY RUN, would send (priority %s):\n%s\n%s\n' "$PRIORITY" "$TITLE" "$MESSAGE"; exit 1
fi
#The token goes in a header read from stdin, so it never shows in the process list
HTTP=$(printf 'X-Gotify-Key: %s\n' "$TOKEN" | curl -s -m 15 -o /dev/null -w '%{http_code}' -H @- \
    --form-string "title=${TITLE}" --form-string "message=${MESSAGE}" --form-string "priority=${PRIORITY}" "${GOTIFY_BASE}/message")
[ "$HTTP" = "200" ] && exit 1
logger -t HighSustCPUAlert "Gotify send FAILED (HTTP ${HTTP:-none}): $TITLE"
exit 2
