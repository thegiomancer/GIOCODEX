#!/usr/bin/env bash
#=================================================================================================================================================
#SusMon-Gotify.sh
#=================================================================================================================================================
#This bash script was designed to send a Gotify notification when something changes on a Linux web server that could mean an intruder or a
#risky change: a new account or SSH key, changed SSH or PAM settings, a new WordPress administrator, PHP files in an upload folder, a backup or
#database dump left in a web root, changed WordPress PHP files, new scheduled jobs, new listening ports or new Docker containers.
#Every run it writes a snapshot of these and compares it with the snapshot of the previous run:
 #Accounts with a login shell or uid 0, and the members of the sudo, google-sudoers, docker, adm, lxd and root groups.
 #SSH keys allowed to log in (fingerprints) in /root, /home/* and /etc/ssh.
 #SSH and PAM settings (sshd_config, sshd_config.d, pam.d), as short file hashes.
 #WordPress administrator accounts (if WP_DB is set).
 #PHP files inside any uploads folder under WEBROOTS (WordPress never needs them; they are a classic web shell).
 #Backup, dump, archive and config copies under WEBROOTS (.bak .old .orig .save .swp ~ .sql .sql.gz .zip .tar .tar.gz .tgz .env, and
  #wp-config copies).
 #Every PHP file of the WordPress site in WP_DIR except uploads and cache (core, plugins, themes), summarized as a count and one combined hash;
 #changed files are listed as new, changed or removed.
 #Cron files (/etc/crontab, /etc/cron.d, user crontabs) as file hashes, and the systemd service and timer files in /etc/systemd/system.
 #Listening TCP ports with their program, and Docker containers (if Docker is installed).
#The snapshot holds names, fingerprints and hashes only, no file contents and no secrets.
#Any difference is sent once, as a short diff, and the full diff is kept in STATE_DIR/history. Changes made on purpose (by you, a package or a
#WordPress update) are reported too: the title says "check it was you". The first run only records a starting point and sends nothing.
#The script is designed to be ran as root every hour, for example from a systemd timer (see the example units below) or from cron with
#"0 * * * * root /srv/scripts/SusMon-Gotify.sh". Keep it root-only (chmod 700), because the Gotify token is inside.
#It needs bash, coreutils, findutils, diffutils, openssh-client (ssh-keygen), iproute2 (ss), curl and logger; mariadb or mysql for the
#WordPress check and docker for the container list are used only when present. The token is sent in a request header read from a pipe, so it
#does not show in the process list. Each alert is also written to the system log with the tag SusMon.
#The notifications:
 #Title:   <hostname>: something changed - check it was you (priority 8)
 #Message: up to 25 changed snapshot lines ("> now", "< before"), up to 15 WordPress PHP files, and where the full diff is kept.
#Exit status: 0 nothing changed, 1 a notification was sent, 2 the notification could not be sent.
#Example systemd units (every hour):
 #/etc/systemd/system/susmon.service: [Service] Type=oneshot, ExecStart=/srv/scripts/SusMon-Gotify.sh, Nice=19, IOSchedulingClass=idle,
  #SuccessExitStatus=1 (exit 1 means an alert was sent, not a failure)
 #/etc/systemd/system/susmon.timer:   [Timer] OnBootSec=10min, OnUnitActiveSec=1h, RandomizedDelaySec=2min; [Install] WantedBy=timers.target
#
#Testing options, set as environment variables (not needed for normal use):
 #SUSMON_STATE_DIR=<folder>   Keep the snapshots somewhere else (a test folder).
 #SUSMON_WEBROOTS="<folders>" Look in other web roots (space separated); SUSMON_WP_DIR=<folder> another WordPress folder.
 #SUSMON_GOTIFY_BASE=<url>    Send to another Gotify base URL including the scheme, for example a local mock server.
 #SUSMON_DRY_RUN=1            Print the notification instead of sending it.
  #A dry run works on a copy of the state in /tmp/susmon-dryrun (unless SUSMON_STATE_DIR is set), so it never changes the real state.
#=================================================================================================================================================

#=================================================================================================================================================
# Variables
#=================================================================================================================================================
BASEURL='notify.domain.com'
TOKEN='H4HG0771M'
WEBROOTS='/var/www'
WP_DIR='/var/www/wordpress'
WP_DB=''
WP_PREFIX='wp_'
STATE_DIR="${SUSMON_STATE_DIR:-/var/lib/susmon}"
WEBROOTS="${SUSMON_WEBROOTS:-$WEBROOTS}"
WP_DIR="${SUSMON_WP_DIR:-$WP_DIR}"
GOTIFY_BASE="${SUSMON_GOTIFY_BASE:-https://${BASEURL}}"
DRY_RUN="${SUSMON_DRY_RUN:-0}"
HOST=$(hostname)
#A dry run works on a copy of the state, so it can never change what the next real run sends
if [ "$DRY_RUN" = "1" ] && [ -z "${SUSMON_STATE_DIR}" ]; then
    rm -rf "/tmp/susmon-dryrun"; cp -a "$STATE_DIR" "/tmp/susmon-dryrun" 2>/dev/null || mkdir -p "/tmp/susmon-dryrun"; STATE_DIR="/tmp/susmon-dryrun"
fi
NEW="$STATE_DIR/snapshot.new"

#=================================================================================================================================================
# Take the snapshot
#=================================================================================================================================================
mkdir -p "$STATE_DIR/history" || exit 2
{
echo "## accounts with a shell or uid 0"
awk -F: '$3==0 || $7 !~ /(nologin|false|sync)$/ {print $1, $3, $7}' /etc/passwd
echo "## admin-like groups"
grep -E '^(sudo|google-sudoers|docker|adm|lxd|root):' /etc/group
echo "## SSH keys allowed to log in"
for F in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys /etc/ssh/authorized_keys*; do
    [ -f "$F" ] && ssh-keygen -lf "$F" 2>/dev/null | awk -v f="$F" '{print f, $2, $NF}'
done | sort
echo "## SSH and PAM settings"
sha256sum /etc/ssh/sshd_config /etc/ssh/sshd_config.d/* /etc/pam.d/* 2>/dev/null | awk '{print substr($1,1,16), $2}'
echo "## WordPress administrators"
[ -n "$WP_DB" ] && mariadb -N -e "SELECT u.user_login FROM \`${WP_DB}\`.\`${WP_PREFIX}users\` u JOIN \`${WP_DB}\`.\`${WP_PREFIX}usermeta\` m ON m.user_id=u.ID WHERE m.meta_key='${WP_PREFIX}capabilities' AND m.meta_value LIKE '%administrator%' ORDER BY 1" 2>&1
echo "## PHP files in upload folders"
find $WEBROOTS -path '*/uploads/*' -type f -iname '*.ph*' 2>/dev/null | sort
echo "## backup, dump, archive and config copies in web roots"
find $WEBROOTS -type f \( -iname '*.bak' -o -iname '*.old' -o -iname '*.orig' -o -iname '*.save' -o -iname '*.swp' -o -iname '*~' \
    -o -iname '*.sql' -o -iname '*.sql.gz' -o -iname '*.zip' -o -iname '*.tar' -o -iname '*.tar.gz' -o -iname '*.tgz' \
    -o -iname '*.env' -o -iname '.env*' -o \( -iname 'wp-config*' ! -name 'wp-config.php' ! -name 'wp-config-sample.php' \) \) 2>/dev/null | sort
echo "## WordPress PHP files (count, and one hash over all of them)"
find "$WP_DIR" -type f -name '*.php' ! -path '*/uploads/*' ! -path '*/cache/*' -print0 2>/dev/null | sort -z | xargs -0 -r sha256sum > "$STATE_DIR/php-hashes.new"
echo "$(wc -l < "$STATE_DIR/php-hashes.new") files, combined $(sha256sum < "$STATE_DIR/php-hashes.new" | cut -c1-16)"
echo "## scheduled jobs"
sha256sum /etc/crontab /etc/cron.d/* /var/spool/cron/crontabs/* 2>/dev/null | awk '{print substr($1,1,16), $2}'
ls /etc/systemd/system/*.service /etc/systemd/system/*.timer /etc/systemd/system/*/*.service /etc/systemd/system/*/*.timer 2>/dev/null
echo "## listening ports"
ss -ltnpH | awk '{split($6,p,"\""); print $4, p[2]}' | sort -u
echo "## Docker containers"
command -v docker >/dev/null && docker ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null | sort
} > "$NEW" 2>&1

#First run: only record the starting point
if [ ! -f "$STATE_DIR/snapshot" ]; then
    mv "$NEW" "$STATE_DIR/snapshot"; mv "$STATE_DIR/php-hashes.new" "$STATE_DIR/php-hashes"; exit 0
fi

#=================================================================================================================================================
# Compare with the previous run (state is updated before the network call)
#=================================================================================================================================================
DIFF=$(diff "$STATE_DIR/snapshot" "$NEW" | grep '^[<>]')
PHPDIFF=$(diff "$STATE_DIR/php-hashes" "$STATE_DIR/php-hashes.new" | awk '/^[<>]/ {s[$3]=s[$3] $1} END {for (f in s) print (s[f] ~ /</ && s[f] ~ />/ ? "changed" : (s[f] ~ />/ ? "new" : "removed")), f}' | sort -k2 | head -n 15)
mv "$NEW" "$STATE_DIR/snapshot"; mv "$STATE_DIR/php-hashes.new" "$STATE_DIR/php-hashes"
[ -n "$DIFF" ] || exit 0
STAMP="$(date +%Y%m%d-%H%M%S)-$$"
printf '%s\n\nWordPress PHP files (new, changed, removed):\n%s\n' "$DIFF" "$PHPDIFF" > "$STATE_DIR/history/$STAMP.diff"
TITLE="${HOST}: something changed - check it was you"
MESSAGE="Changes since the last check (> now, < before):
$(echo "$DIFF" | head -n 25)
${PHPDIFF:+
WordPress PHP files:
$PHPDIFF}
Full diff: $STATE_DIR/history/$STAMP.diff"

#=================================================================================================================================================
# Send
#=================================================================================================================================================
logger -t SusMon "$TITLE (see $STATE_DIR/history/$STAMP.diff)"
if [ "$DRY_RUN" = "1" ]; then
    printf 'DRY RUN, would send (priority 8):\n%s\n%s\n' "$TITLE" "$MESSAGE"; exit 1
fi
#The token goes in a header read from stdin, so it never shows in the process list
HTTP=$(printf 'X-Gotify-Key: %s\n' "$TOKEN" | curl -s -m 15 -o /dev/null -w '%{http_code}' -H @- \
    --form-string "title=${TITLE}" --form-string "message=${MESSAGE}" --form-string "priority=8" "${GOTIFY_BASE}/message")
[ "$HTTP" = "200" ] && exit 1
logger -t SusMon "Gotify send FAILED (HTTP ${HTTP:-none}): $TITLE"
exit 2
