#!/bin/bash
#==========================================================================================
# PAMLoginNotifier-Gotify.sh
# Purpose: Sends a Gotify notification when an SSH session starts and another when it ends,
#          for every kind of session: an interactive shell, a single command, scp/sftp or a
#          tunnel. PAM runs it (pam_exec), so unlike a /etc/profile.d login script a client
#          cannot skip it, and it also reports logouts and dropped connections. Each message
#          says who, from where, to which address and port, what kind of session, how long a
#          finished session lasted, and which SSH sessions are open right now.
# Usage:   1. Put it in a root-owned folder (for example /srv/scripts/), fill in BASEURL and
#             TOKEN below, then make it root-only (the token is inside; PAM runs it as root):
#               sudo chown root:root /srv/scripts/PAMLoginNotifier-Gotify.sh
#               sudo chmod 700 /srv/scripts/PAMLoginNotifier-Gotify.sh
#          2. Add this as the last line of /etc/pam.d/sshd (no sshd restart needed):
#               session optional pam_exec.so quiet /srv/scripts/PAMLoginNotifier-Gotify.sh
#             "optional" means a failure in this script can never block a login.
#          3. Test by hand (sends one real notification):
#               sudo PAM_SERVICE=sshd PAM_TYPE=open_session PAM_USER=test PAM_RHOST=192.0.2.1 /srv/scripts/PAMLoginNotifier-Gotify.sh
#          4. Retire any /etc/profile.d login notifier, or terminal logins are reported twice.
# Notes:   - A dropped connection is reported once sshd notices it, after ClientAliveInterval
#            x ClientAliveCountMax seconds (sshd_config; 120 x 3 = up to 6 minutes).
#          - A crash, a reboot or a killed sshd sends no logout notification.
#          - Failed logins never reach PAM's session stage, so they send nothing.
#          - A client sharing one connection for many commands (ssh ControlMaster) gives one
#            login and one logout for the whole connection.
#          - Open sessions are tracked in STATE_DIR, which is emptied at every reboot.
# Deps:    bash, curl, setsid (util-linux), pam_exec, OpenSSH sshd with UsePAM yes (sshd hands
#          SSH_CONNECTION to PAM). Tested on Debian 12 with OpenSSH 9.2.
# Version: v1 2026-12-20 - first release; replaces the /etc/profile.d sshNotify-Gotify.sh
#==========================================================================================
#Input your Gotify base URL here as well as the app token:
BASEURL='notify.domain.com'
TOKEN='YourGotifyAppToken'
PRIORITY_LOGIN=7
PRIORITY_LOGOUT=5
LOG="/var/log/PAMLoginNotifier.log"
STATE_DIR="/run/PAMLoginNotifier"
CURL="curl"
GOTIFY_TRIES=2
GOTIFY_RETRY_WAIT=5
#PAM starts this with an almost empty environment
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
#==========================================================================================

#Only SSH session start and end; ignore anything else PAM calls this for
[ "$PAM_SERVICE" = "sshd" ] || exit 0
case "$PAM_TYPE" in
    open_session)  EVENT="Login";  PRIORITY="$PRIORITY_LOGIN" ;;
    close_session) EVENT="Logout"; PRIORITY="$PRIORITY_LOGOUT" ;;
    *) exit 0 ;;
esac

#=====Who, from where, to where
#SSH_CONNECTION = "client_ip client_port server_ip server_port", put into the PAM environment by sshd
read -r CLIENTIP CLIENTPORT SERVERIP SERVERPORT <<< "$SSH_CONNECTION"
CLIENTIP="${CLIENTIP:-${PAM_RHOST:-unknown}}"
SERVERIP="${SERVERIP:-$(hostname -I | awk '{print $1}')}"
SSHUSER="${PAM_USER:-unknown}"
HOST="$(hostname)"
NOW_EPOCH="$(date +%s)"
EVENTTIME="$(date -d "@$NOW_EPOCH" '+%Y.%m.%d %H:%M:%S %Z')"
#PAM_TTY is "ssh" when the client asked for no terminal
case "$PAM_TTY" in
    ""|ssh) KIND="no terminal (a command, file copy or tunnel)" ;;
    *)      KIND="terminal ${PAM_TTY#/dev/}" ;;
esac

#=====Track open sessions (one file per connection; the client IP and port name it)
mkdir -p -m 700 "$STATE_DIR"
STATE_FILE="$STATE_DIR/$(printf '%s' "${CLIENTIP}_${CLIENTPORT:-noport}_$SSHUSER" | tr -c 'A-Za-z0-9._:-' '_')"
DURATION=""
if [ "$EVENT" = "Login" ]; then
    echo "$NOW_EPOCH $SSHUSER $CLIENTIP" > "$STATE_FILE"
else
    START_EPOCH="$(awk '{print $1}' "$STATE_FILE" 2>/dev/null)"
    rm -f "$STATE_FILE"
    if [ -n "$START_EPOCH" ]; then
        SECS=$(( NOW_EPOCH - START_EPOCH ))
        DURATION="$(printf '%dh %02dm %02ds' $((SECS / 3600)) $((SECS % 3600 / 60)) $((SECS % 60)))"
    fi
fi
OPEN_COUNT=0
OPEN_LIST=""
for F in "$STATE_DIR"/*; do
    [ -f "$F" ] || continue
    read -r _ OPEN_USER OPEN_IP < "$F"
    OPEN_COUNT=$((OPEN_COUNT + 1))
    OPEN_LIST="${OPEN_LIST:+$OPEN_LIST, }$OPEN_USER from $OPEN_IP"
done

#=====Build the notification
TITLE="SSH $EVENT Alert for ${SSHUSER}@${HOST}"
if [ "$EVENT" = "Login" ]; then
    MESSAGE="${SSHUSER} logged in via SSH on ${HOST} at ${SERVERIP} over port ${SERVERPORT:-?} from ${CLIENTIP} (client port ${CLIENTPORT:-?}) on ${EVENTTIME}, ${KIND}."
else
    MESSAGE="${SSHUSER} logged out of SSH, or the connection dropped, on ${HOST} at ${SERVERIP} over port ${SERVERPORT:-?} from ${CLIENTIP} (client port ${CLIENTPORT:-?}) on ${EVENTTIME}, ${KIND}. Session length: ${DURATION:-unknown (login not recorded)}."
fi
MESSAGE="$MESSAGE Open SSH sessions now: $OPEN_COUNT${OPEN_LIST:+ ($OPEN_LIST)}."
echo "$EVENTTIME $EVENT user=$SSHUSER from=$CLIENTIP:${CLIENTPORT:-?} tty=${PAM_TTY:-none} length=${DURATION:--} open=$OPEN_COUNT" >> "$LOG"

#=====Send it in the background, detached, so a login or logout never waits on Gotify
export TITLE MESSAGE PRIORITY TOKEN BASEURL CURL GOTIFY_TRIES GOTIFY_RETRY_WAIT LOG EVENTTIME
setsid -f bash -c '
    for TRY in $(seq 1 "$GOTIFY_TRIES"); do
        HTTP="$("$CURL" -s -m 10 -o /dev/null -w "%{http_code}" \
            --form-string "title=$TITLE" --form-string "message=$MESSAGE" --form-string "priority=$PRIORITY" \
            "https://$BASEURL/message?token=$TOKEN")"
        RC=$?
        #Retry only when no connection was made (6 = name lookup, 7 = connect); after that Gotify may already have it
        [ "$RC" -ne 6 ] && [ "$RC" -ne 7 ] && break
        [ "$TRY" -lt "$GOTIFY_TRIES" ] && sleep "$GOTIFY_RETRY_WAIT"
    done
    echo "$EVENTTIME gotify $([ "$HTTP" = "200" ] && echo sent || echo FAILED) (HTTP ${HTTP:-none}, curl exit $RC, try $TRY)" >> "$LOG"
' </dev/null >/dev/null 2>&1
exit 0
