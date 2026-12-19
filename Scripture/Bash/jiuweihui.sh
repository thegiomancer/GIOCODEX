#!/usr/bin/env bash
#=================================================================================================================================================
#jiuweihui.sh
#=================================================================================================================================================
#This bash script takes a daily snapshot of every open Firefox tab and a backup of the Firefox bookmarks on Linux, so a bad session restore
#or lost bookmarks can be recovered from later. It is the Linux version of jiuweihui.ps1: same files, same folder layout, same notifications.
#It never opens, closes, or writes to Firefox or its profile: it only reads the session file and copies of the databases Firefox keeps on disk.
#Each run writes three dated files into <BACKUP_ROOT>/<YYYY>/<MM-MonthName>/ :
 #YYYY-MM-DD_HHmm_firefox-session.jsonlz4  (byte copy of Firefox's live session file, restorable into Firefox)
 #YYYY-MM-DD_HHmm_firefox-tabs.txt         (every window and tab: title, URL, last accessed, plus recently closed tabs)
 #YYYY-MM-DD_HHmm_firefox-tabs.html        (same list with clickable links)
#If Firefox is running and its history database is more than STALE_HOURS hours newer than its session file, a STALE warning is written
#to the top of the tab list and to the log and a Gotify notification is sent. This catches a Firefox that has stopped saving its session:
#browsing keeps landing in history, but tabs opened since the last session save would be lost on a crash or a bad restore.
#When you see it, restart Firefox so it writes a fresh session file.
#Plain file age is not used because Firefox does not rewrite the session file while nothing changes (idle PC).
#Each run also backs up the bookmarks into <BOOKMARK_ROOT>/<YYYY>/<MM-MonthName>/ :
 #YYYY-MM-DD_HHmm_firefox-bookmarks.html     (CURRENT bookmarks read from a copy of places.sqlite; standard bookmarks HTML:
                                             #open it in a browser, or import it into Firefox / any browser)
 #YYYY-MM-DD_HHmm_firefox-bookmarks.jsonlz4  (byte copy of Firefox's newest automatic bookmark backup from the profile's bookmarkbackups
                                             #folder; Firefox makes those about once a day, so this one can be up to a day older than the HTML)
#The tab snapshot and the bookmark backup run independently: if one fails the other still runs.
#A failed part writes YYYY-MM-DD_HHmm_firefox-tabs-FAILED.log or YYYY-MM-DD_HHmm_firefox-bookmarks-FAILED.log (error, profile, files tried,
#error output) into that part's own <YYYY>/<MM-MonthName>/ folder, also prints it to the log, sends a Gotify notification,
#and the run exits with code 1.
#Needs bash, python3 (standard library only, used to decode Firefox's mozLz4 files and read SQLite), curl, and pgrep (procps). No root needed.
#The Firefox profile is found from profiles.ini in ~/.mozilla/firefox, ~/.config/mozilla/firefox, the Snap folder
#(~/snap/firefox/common/.mozilla/firefox) or the Flatpak folder (~/.var/app/org.mozilla.firefox/.mozilla/firefox), in that order.
#Usage:
 #'jiuweihui.sh'                          Auto-detect the profile, stale threshold 2 hours.
 #'jiuweihui.sh --profile <folder>'       Use this profile folder instead.
 #'jiuweihui.sh --stale-hours -1'         Forces a stale warning while Firefox is running, useful as a test.
#The script is designed to run as the Firefox user (not root) and be called via that user's cron job, for example daily at 12:00 PM:
 #0 12 * * * /home/user/jiuweihui.sh > "/home/user/Backups/Firefox/Firefox Tab Backups/debug.log" 2>&1
#Cron skips a run while the PC is off. To catch up on a missed run instead, use a systemd user timer with Persistent=true.
#How to restore from a snapshot:
 #Option 1: open the dated .html file and reopen the tabs you need from it.
 #Option 2 (full restore): close Firefox completely, copy the dated _firefox-session.jsonlz4 into the profile folder
  #renamed to sessionstore.jsonlz4, then start Firefox. Back up the existing sessionstore.jsonlz4 and sessionstore-backups folder first.
#How to restore bookmarks:
 #From the HTML (newest): Firefox > Bookmarks > Manage Bookmarks > Import and Backup > Import Bookmarks from HTML (adds them alongside existing ones).
 #From the .jsonlz4 (Firefox's native format, replaces ALL current bookmarks): Manage Bookmarks > Import and Backup > Restore > Choose File.
#Testing options, set as environment variables (not needed for normal use):
 #JWH_BACKUP_ROOT=<folder>    Write the tab snapshots to another folder.
 #JWH_BOOKMARK_ROOT=<folder>  Write the bookmark backups to another folder.
 #JWH_ASSUME_RUNNING=1        Treat Firefox as running (for testing the stale warning on a machine where it is not).
 #JWH_DRY_RUN=1               Print the notifications instead of sending them.
#=================================================================================================================================================

#=================================================================================================================================================
# Variables
#=================================================================================================================================================
#Error on unset variables (-u) and fail pipelines on first error (-o pipefail). Exit-on-error (-e) is switched on inside each part below,
#so a failure in the tab snapshot does not stop the bookmark backup:
set -uo pipefail

#Optional overrides: the Firefox profile folder (auto-detected when empty) and the stale threshold in hours:
PROFILE_DIR=""
STALE_HOURS="2"
while [ $# -gt 0 ]; do
    case "$1" in
        -p|--profile|-s|--stale-hours)
            if [ $# -lt 2 ]; then echo "$1 needs a value" >&2; exit 2; fi
            case "$1" in -p|--profile) PROFILE_DIR="$2" ;; *) STALE_HOURS="$2" ;; esac
            shift 2 ;;
        *)
            echo "Unknown argument: $1 (use --profile <folder> or --stale-hours <hours>)" >&2; exit 2 ;;
    esac
done
if ! [[ "$STALE_HOURS" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then echo "--stale-hours must be a number, got: $STALE_HOURS" >&2; exit 2; fi

#This is the root directory which snapshots are placed in (a year/month folder tree is created under it):
BACKUP_ROOT="${JWH_BACKUP_ROOT:-$HOME/Backups/Firefox/Firefox Tab Backups}"

#This is the root directory which bookmark backups are placed in (same year/month folder tree; bookmark files are small and kept forever):
BOOKMARK_ROOT="${JWH_BOOKMARK_ROOT:-$HOME/Backups/Firefox/Firefox Bookmarks Backups}"

#Days to keep the .jsonlz4 session copies (the .txt and .html tab lists are kept forever). Set to 0 to keep everything:
SESSION_RETENTION_DAYS=90

#Gotify base URL:
GOTIFY_URL="notify.domain.com"
#Gotify token (Firefox backup app):
GOTIFY_TOKEN="H4HG0771M"

#Print the notifications instead of sending them when set to 1:
DRY_RUN="${JWH_DRY_RUN:-0}"

#Hostname of this computer, shown in the notification title (bash sets HOSTNAME itself, including under cron):
HOST_NAME="${HOSTNAME:-$(uname -n)}"

#Run time, used for every file name in this run. Month folder names are always English (LC_ALL=C), for example 12-December:
NOW_EPOCH="$(date +%s)"
STAMP="$(date -d "@$NOW_EPOCH" +%Y-%m-%d_%H%M)"
NOW_TEXT="$(date -d "@$NOW_EPOCH" '+%Y-%m-%d %H:%M')"
MONTH_PATH="$(date -d "@$NOW_EPOCH" +%Y)/$(LC_ALL=C date -d "@$NOW_EPOCH" +%m-%B)"

#=================================================================================================================================================
# Python helper
#=================================================================================================================================================
#Bash cannot decode Firefox's mozLz4 files or read SQLite on its own, so this small python3 program (standard library only) does that part.
#  tabs <session file copy> <original session file> <profile> <txt> <html> <now text> <stamp> <firefox running 0/1> <stale hours>
#      Writes the tab list files and prints: RESULT|windows|tabs|session last updated|stale 0/1|hours history is newer
#  bookmarks <places.sqlite copy> <html> <now text> <host>
#      Writes the bookmarks HTML and prints: RESULT|bookmarks|folders
#On an error it prints "ERROR: <reason>" to stderr and exits 1.
IFS= read -r -d '' PY_HELPER <<'PYTHON'
import datetime, html, json, os, sqlite3, sys

def fmt_ms(ms):
    #Firefox millisecond epoch values to local time text:
    if not ms:
        return "-"
    return datetime.datetime.fromtimestamp(int(float(ms)) / 1000).strftime("%Y-%m-%d %H:%M")

def decode_mozlz4(d):
    #Firefox mozLz4 = 8-byte magic + 4-byte size + one raw LZ4 block:
    if len(d) < 12 or d[:8] != b"mozLz40\0":
        raise ValueError("Not a mozLz4 file")
    o = bytearray(); i = 12; n = len(d)
    while i < n:
        t = d[i]; i += 1
        lit = t >> 4
        if lit == 15:
            while True:
                b = d[i]; i += 1; lit += b
                if b != 255: break
        o += d[i:i + lit]; i += lit
        if i >= n: break
        off = d[i] | (d[i + 1] << 8); i += 2
        m = t & 15
        if m == 15:
            while True:
                b = d[i]; i += 1; m += b
                if b != 255: break
        m += 4
        s = len(o) - off
        if off == 0 or s < 0:
            raise ValueError("Corrupt mozLz4 data")
        if off >= m:
            o += o[s:s + m]
        else:
            chunk = bytes(o[s:])
            o += (chunk * (m // off + 1))[:m]
    return o.decode("utf-8", errors="replace")

def enc(s):
    #HTML-encode the same way as jiuweihui.ps1 (.NET WebUtility.HtmlEncode), so both versions write identical files:
    #&<>" as named entities, ' as &#39;, and characters 160-255 as numeric entities.
    s = html.escape("" if s is None else str(s), quote=True).replace("&#x27;", "&#39;")
    return "".join("&#%d;" % ord(c) if 160 <= ord(c) <= 255 else c for c in s)

def tabs(session_file, source, profile, txt_file, html_file, now_text, stamp, running, stale_hours):
    with open(session_file, "rb") as f:
        session = json.loads(decode_mozlz4(f.read()))
    windows = session.get("windows") or []
    tab_count = sum(len(w.get("tabs") or []) for w in windows)
    last_update = (session.get("session") or {}).get("lastUpdate")

    #Stale test: Firefox only rewrites the session file when tab state changes, so plain file age gives false alarms when the PC is idle.
    #Instead compare it with the history database: if history (places.sqlite / -wal) was written well AFTER the session's last update,
    #browsing happened that the session file did not capture.
    age_hours = None
    if last_update:
        times = [os.path.getmtime(os.path.join(profile, n)) for n in ("places.sqlite", "places.sqlite-wal") if os.path.isfile(os.path.join(profile, n))]
        if times:
            age_hours = (max(times) - float(last_update) / 1000) / 3600
    is_stale = running and age_hours is not None and age_hours > stale_hours

    txt = []; htm = []
    txt.append("Firefox tab snapshot " + now_text)
    txt.append("Profile: " + profile)
    txt.append("Source: " + source)
    txt.append("Session last updated: %s   Firefox running: %s" % (fmt_ms(last_update), "True" if running else "False"))
    txt.append("Windows: %d   Tabs: %d" % (len(windows), tab_count))
    if is_stale:
        txt.append("WARNING: Firefox history is %s hours newer than the session file. Tabs opened since the session update are NOT in this snapshot." % format(age_hours, ",.1f"))
    txt.append("")

    htm.append('<!DOCTYPE html><html><head><meta charset="utf-8"><title>Firefox tabs %s</title>' % stamp)
    htm.append("<style>body{font-family:Segoe UI,Arial,sans-serif;margin:24px}h2{border-bottom:1px solid #ccc;margin-top:28px}td{padding:1px 8px;vertical-align:top}td.d{color:#666;white-space:nowrap}a{text-decoration:none}.warn{color:#b00;font-weight:bold}</style></head><body>")
    htm.append("<h1>Firefox tab snapshot %s</h1>" % now_text)
    htm.append("<p>Session last updated %s. %d windows, %d tabs.</p>" % (fmt_ms(last_update), len(windows), tab_count))
    if is_stale:
        htm.append('<p class="warn">Firefox history is %s hours newer than the session file. Tabs opened since the session update are not in this snapshot.</p>' % format(age_hours, ",.1f"))

    for win_num, w in enumerate(windows, 1):
        wtabs = w.get("tabs") or []
        #Tab group names, when the window uses tab groups:
        group_names = {str(g.get("id")): str(g.get("name") or "") for g in (w.get("groups") or []) if g and "id" in g}
        txt.append("=" * 100)
        txt.append("Window %d (%d tabs)" % (win_num, len(wtabs)))
        txt.append("=" * 100)
        htm.append("<h2>Window %d (%d tabs)</h2><table>" % (win_num, len(wtabs)))
        for tab_num, t in enumerate(wtabs, 1):
            entries = t.get("entries") or []
            url = ""; title = ""
            if entries:
                idx = int(t.get("index", 1))
                if idx < 1 or idx > len(entries):
                    idx = len(entries)
                e = entries[idx - 1]
                url = str(e.get("url") or ""); title = str(e.get("title") or "")
            if not title:
                title = url
            marks = []
            if t.get("pinned"):
                marks.append("pinned")
            if t.get("groupId"):
                gid = str(t["groupId"])
                marks.append("group: " + group_names[gid] if group_names.get(gid) else "group")
            mark_text = " [" + ", ".join(marks) + "]" if marks else ""
            accessed = fmt_ms(t.get("lastAccessed"))
            txt.append("%4d. %s%s" % (tab_num, title, mark_text))
            txt.append("      " + url)
            txt.append("      last accessed " + accessed)
            htm.append('<tr><td class="d">%d</td><td class="d">%s</td><td><a href="%s" target="_blank">%s</a>%s</td></tr>' % (tab_num, accessed, enc(url), enc(title), enc(mark_text)))
        htm.append("</table>")

        #Recently closed tabs in this window:
        closed = w.get("_closedTabs") or []
        if closed:
            txt.append("")
            txt.append("  Recently closed tabs in window %d:" % win_num)
            htm.append("<h3>Recently closed tabs in window %d</h3><table>" % win_num)
            for c in closed:
                centries = (c.get("state") or {}).get("entries") or []
                if not centries:
                    continue
                ce = centries[-1]
                ctitle = str(ce.get("title") or "") or str(ce.get("url") or "")
                txt.append("    closed %s  %s" % (fmt_ms(c.get("closedAt")), ctitle))
                txt.append("      " + str(ce.get("url") or ""))
                htm.append('<tr><td class="d">closed %s</td><td><a href="%s" target="_blank">%s</a></td></tr>' % (fmt_ms(c.get("closedAt")), enc(ce.get("url")), enc(ctitle)))
            htm.append("</table>")
        txt.append("")

    #Recently closed windows:
    closed_windows = session.get("_closedWindows") or []
    if closed_windows:
        txt.append("=" * 100)
        txt.append("Recently closed windows")
        txt.append("=" * 100)
        htm.append("<h2>Recently closed windows</h2><table>")
        for cw in closed_windows:
            for t in cw.get("tabs") or []:
                entries = t.get("entries") or []
                if not entries:
                    continue
                e = entries[-1]
                title = str(e.get("title") or "") or str(e.get("url") or "")
                txt.append("    closed %s  %s" % (fmt_ms(cw.get("closedAt")), title))
                txt.append("      " + str(e.get("url") or ""))
                htm.append('<tr><td class="d">closed %s</td><td><a href="%s" target="_blank">%s</a></td></tr>' % (fmt_ms(cw.get("closedAt")), enc(e.get("url")), enc(title)))
        htm.append("</table>")
    htm.append("</body></html>")

    with open(txt_file, "w", encoding="utf-8-sig", newline="\n") as f:
        f.write("\n".join(txt) + "\n")
    with open(html_file, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(htm) + "\n")
    age_text = "" if age_hours is None else format(age_hours, ",.1f")
    print("RESULT|%d|%d|%s|%d|%s" % (len(windows), tab_count, fmt_ms(last_update), 1 if is_stale else 0, age_text))

def bookmarks(db_file, html_file, now_text, host):
    con = sqlite3.connect(db_file)
    try:
        rows = con.execute(
            "SELECT b.id, b.parent, b.type, b.position, b.title, p.url, b.dateAdded, b.lastModified, b.fk, k.keyword, b.guid "
            "FROM moz_bookmarks b LEFT JOIN moz_places p ON p.id = b.fk LEFT JOIN moz_keywords k ON k.place_id = b.fk ORDER BY b.parent, b.position").fetchall()
    finally:
        con.close()
    if not rows:
        raise ValueError("places.sqlite has no bookmarks")

    #Rows arrive sorted by parent then position, so each folder's list is already in display order.
    #Row columns: 0 id, 1 parent, 2 type (1 bookmark, 2 folder, 3 separator), 3 position, 4 title, 5 url, 6 dateAdded, 7 lastModified, 8 fk, 9 keyword, 10 guid
    children = {}; by_id = {}
    for r in rows:
        by_id[r[0]] = r
        children.setdefault(r[1], []).append(r)
    roots = {r[10]: r[0] for r in rows if r[10] in ("menu________", "toolbar_____", "tags________", "unfiled_____", "mobile______")}

    #Tags live as folders under the tags root; map each place (fk) to its tag names:
    tags_of = {}
    for tag_folder in children.get(roots.get("tags________"), []):
        for t in children.get(tag_folder[0], []):
            if t[8] is not None:
                tags_of.setdefault(t[8], []).append(str(tag_folder[4] or ""))

    sec = lambda us: "0" if us is None else str(round(us / 1000000))
    out = []

    def write_folder(folder_id, indent):
        for r in children.get(folder_id, []):
            if r[2] == 1:
                attr = 'HREF="%s" ADD_DATE="%s" LAST_MODIFIED="%s"' % (enc(r[5]), sec(r[6]), sec(r[7]))
                if r[9]:
                    attr += ' SHORTCUTURL="%s"' % enc(r[9])
                if r[8] is not None and r[8] in tags_of:
                    attr += ' TAGS="%s"' % enc(",".join(tags_of[r[8]]))
                out.append("%s<DT><A %s>%s</A>" % (indent, attr, enc(r[4])))
            elif r[2] == 2:
                out.append('%s<DT><H3 ADD_DATE="%s" LAST_MODIFIED="%s">%s</H3>' % (indent, sec(r[6]), sec(r[7]), enc(r[4])))
                out.append(indent + "<DL><p>")
                write_folder(r[0], indent + "    ")
                out.append(indent + "</DL><p>")
            elif r[2] == 3:
                out.append(indent + "<HR>")

    sys.setrecursionlimit(10000)
    out.append("<!DOCTYPE NETSCAPE-Bookmark-file-1>")
    out.append("<!-- Firefox bookmarks backup made by jiuweihui.sh on %s from %s -->" % (now_text, host))
    out.append('<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">')
    out.append("<TITLE>Bookmarks</TITLE>")
    out.append("<H1>Bookmarks Menu</H1>")
    out.append("")
    out.append("<DL><p>")
    if "menu________" in roots:
        write_folder(roots["menu________"], "    ")
    for guid, name, flag in (("toolbar_____", "Bookmarks Toolbar", "PERSONAL_TOOLBAR_FOLDER"),
                             ("unfiled_____", "Other Bookmarks", "UNFILED_BOOKMARKS_FOLDER"),
                             ("mobile______", "Mobile Bookmarks", "MOBILE_BOOKMARKS_FOLDER")):
        if guid not in roots:
            continue
        fid = roots[guid]
        if guid != "toolbar_____" and fid not in children:
            continue
        r = by_id[fid]
        out.append('    <DT><H3 ADD_DATE="%s" LAST_MODIFIED="%s" %s="true">%s</H3>' % (sec(r[6]), sec(r[7]), flag, name))
        out.append("    <DL><p>")
        write_folder(fid, "        ")
        out.append("    </DL><p>")
    out.append("</DL>")
    with open(html_file, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    print("RESULT|%d|%d" % (sum(1 for r in rows if r[2] == 1), sum(1 for r in rows if r[2] == 2)))

try:
    a = sys.argv[1:]
    if a[0] == "tabs":
        tabs(a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8] == "1", float(a[9]))
    elif a[0] == "bookmarks":
        bookmarks(a[1], a[2], a[3], a[4])
    else:
        raise ValueError("unknown command " + a[0])
except Exception as ex:
    import traceback
    traceback.print_exc()
    print("ERROR: %s: %s" % (type(ex).__name__, ex), file=sys.stderr)
    sys.exit(1)
PYTHON

#=================================================================================================================================================
# Functions
#=================================================================================================================================================
#Send a Gotify notification (--form-string so message text is never read as a file):
#Every notification is tagged with this computer's hostname so the source is clear when several PCs report to the same Gotify app.
send_gotify() {
    local title="[$HOST_NAME] $1" message="$2" rc=0
    if [ "$DRY_RUN" = "1" ]; then
        printf 'DRY RUN notification:\n  Title:   %s\n  Message: %s\n' "$title" "$message"
        return 0
    fi
    curl -X POST -fs -o /dev/null --retry 1 "https://${GOTIFY_URL}/message?token=${GOTIFY_TOKEN}" --form-string "title=$title" --form-string "message=$message" || rc=$?
    if [ "$rc" -ne 0 ]; then echo "Gotify notification failed (curl exit $rc)"; fi
}

#Print an error that the failure handler picks up as the reason, then stop the part:
fail() {
    echo "ERROR: $*" >&2
    exit 1
}

#Find the profile Firefox actually launches ([Install...] Default= in profiles.ini, else the [Profile...] marked Default=1):
resolve_profile() {
    local root ini def
    for root in "$HOME/.mozilla/firefox" "${XDG_CONFIG_HOME:-$HOME/.config}/mozilla/firefox" \
                "$HOME/snap/firefox/common/.mozilla/firefox" "$HOME/.var/app/org.mozilla.firefox/.mozilla/firefox"; do
        ini="$root/profiles.ini"
        [ -f "$ini" ] || continue
        def="$(tr -d '\r' < "$ini" | awk '/^\[/ { inst = ($0 ~ /^\[Install/) } inst && /^Default=/ { print substr($0, 9); exit }')"
        if [ -z "$def" ]; then
            def="$(tr -d '\r' < "$ini" | awk '
                /^\[/ { if (prof && d && p != "") { print p; done = 1; exit } prof = ($0 ~ /^\[Profile/); p = ""; d = 0; next }
                prof && /^Path=/ { p = substr($0, 6) }
                prof && /^Default=1/ { d = 1 }
                END { if (!done && prof && d && p != "") print p }')"
        fi
        if [ -n "$def" ]; then
            case "$def" in /*) echo "$def" ;; *) echo "$root/$def" ;; esac
            return 0
        fi
    done
    echo "ERROR: Could not find the default Firefox profile in profiles.ini (looked in ~/.mozilla/firefox, ~/.config/mozilla/firefox, Snap and Flatpak)" >&2
    return 1
}

#Is Firefox running for this user? (The main process is named firefox, firefox-bin, firefox-esr or GeckoMain depending on the distro.)
firefox_running() {
    [ "${JWH_ASSUME_RUNNING:-0}" = "1" ] && return 0
    pgrep -u "$(id -u)" -x 'firefox|firefox-bin|firefox-esr|GeckoMain' > /dev/null 2>&1
}

#Last modified time of a file in epoch seconds:
mtime() {
    stat -c %Y "$1"
}

#Run one part (tab snapshot or bookmark backup) in a subshell with exit-on-error, and handle its failure:
#writes the dated FAILED.log into the part's year/month folder, prints it, and sends a Gotify notification.
#$1 = part name (tabs or bookmarks), $2 = that part's backup root, $3 = function to run, $4 = label for messages.
RUN_FAILED=0
run_part() {
    local part="$1" root="$2" fn="$3" label="$4" rc reason fail_dir fail_file msg
    ERR_FILE="$(mktemp)"; TRIED_FILE="$(mktemp)"
    ( set -Eeo pipefail; trap 'echo "line $LINENO: command failed (exit $?): $BASH_COMMAND" >&2' ERR; "$fn" ) 2> "$ERR_FILE"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        RUN_FAILED=1
        reason="$(grep '^ERROR: ' "$ERR_FILE" | tail -n 1 | cut -c 8-)"
        [ -n "$reason" ] || reason="$(grep -v '^[[:space:]]*$' "$ERR_FILE" | tail -n 1)"
        [ -n "$reason" ] || reason="exit code $rc"
        msg="$label failed at $NOW_TEXT: $reason"
        echo "FAILED: $msg"
        fail_dir="$root/$MONTH_PATH"
        fail_file="$fail_dir/${STAMP}_firefox-$part-FAILED.log"
        if mkdir -p "$fail_dir" && {
            echo "Firefox $part backup FAILED"
            echo "Time: $(date -d "@$NOW_EPOCH" '+%Y-%m-%d %H:%M:%S')"
            echo "Computer: $HOST_NAME   User: $(id -un)"
            echo "Profile: $PROFILE_DIR"
            echo "Firefox running: $(firefox_running && echo True || echo False)"
            echo "Error: $reason"
            echo ""
            echo "Files tried:"
            if [ -s "$TRIED_FILE" ]; then sed 's/^/  /' "$TRIED_FILE"; else echo "  (none reached)"; fi
            echo ""
            echo "Error output:"
            cat "$ERR_FILE"
        } > "$fail_file"; then
            echo "Failure log written to $fail_file"
            msg="$msg Details: $fail_file"
        else
            echo "Could not write the failure log to $fail_file"
        fi
        send_gotify "Jiuweihui: $label FAILED" "$msg"
    elif [ -s "$ERR_FILE" ]; then
        cat "$ERR_FILE"
    fi
    rm -f "$ERR_FILE" "$TRIED_FILE"
}

#=================================================================================================================================================
# Snapshot
#=================================================================================================================================================
tab_snapshot() {
    command -v python3 > /dev/null || fail "python3 is not installed"
    [ -n "$PROFILE_DIR" ] || PROFILE_DIR="$(resolve_profile)"
    [ -d "$PROFILE_DIR" ] || fail "Profile folder not found: $PROFILE_DIR"

    #Pick the freshest session file. While Firefox runs it keeps sessionstore-backups/recovery.jsonlz4 current (every ~15 s);
    #after a clean exit the session lives in sessionstore.jsonlz4 instead:
    local running=0 clean_exit candidates candidate try month_dir work_copy session_copy txt_file html_file result
    firefox_running && running=1
    candidates=("$PROFILE_DIR/sessionstore-backups/recovery.jsonlz4" "$PROFILE_DIR/sessionstore-backups/recovery.baklz4")
    clean_exit="$PROFILE_DIR/sessionstore.jsonlz4"
    if [ "$running" = "0" ] && [ -f "$clean_exit" ]; then
        if [ ! -f "${candidates[0]}" ] || [ "$(mtime "$clean_exit")" -gt "$(mtime "${candidates[0]}")" ]; then
            candidates=("$clean_exit" "${candidates[@]}")
        fi
    fi

    #Create the year/month folder, for example .../2026/12-December:
    month_dir="$BACKUP_ROOT/$MONTH_PATH"
    mkdir -p "$month_dir"
    session_copy="$month_dir/${STAMP}_firefox-session.jsonlz4"
    txt_file="$month_dir/${STAMP}_firefox-tabs.txt"
    html_file="$month_dir/${STAMP}_firefox-tabs.html"
    work_copy="$session_copy.part"

    #Copy and decode the first candidate that works (retry once per file in case Firefox is mid-rename). The copy is what gets decoded,
    #so the saved session file always matches the tab list:
    result=""
    for candidate in "${candidates[@]}"; do
        if [ ! -f "$candidate" ]; then echo "$candidate : not found" >> "$TRIED_FILE"; continue; fi
        for try in 1 2; do
            if cp -f "$candidate" "$work_copy" 2>> "$TRIED_FILE" &&
               result="$(python3 -c "$PY_HELPER" tabs "$work_copy" "$candidate" "$PROFILE_DIR" "$txt_file" "$html_file" "$NOW_TEXT" "$STAMP" "$running" "$STALE_HOURS" 2> "$work_copy.err")"; then
                mv -f "$work_copy" "$session_copy"
                break 2
            fi
            echo "$candidate : $(grep '^ERROR: ' "$work_copy.err" | tail -n 1 | cut -c 8-)" >> "$TRIED_FILE"
            result=""
            sleep 2
        done
    done
    rm -f "$work_copy" "$work_copy.err"
    [ -n "$result" ] || fail "No readable Firefox session file. $(paste -sd '|' "$TRIED_FILE" | sed 's/|/ | /g')"

    local windows tabs last_update stale age
    IFS='|' read -r _ windows tabs last_update stale age <<< "$result"
    echo "$(date '+%Y-%m-%d %H:%M:%S') Snapshot OK: $windows windows, $tabs tabs, session updated $last_update, source $candidate -> $month_dir"

    #=============================================================================================================================================
    # Stale session warning and alert
    #=============================================================================================================================================
    if [ "$stale" = "1" ]; then
        local msg="Firefox is running and its history is $age hours newer than its session file (session last updated $last_update). Tabs opened since then would be lost on a crash or bad restore. Restart Firefox soon. Snapshot saved to $txt_file"
        echo "STALE: $msg"
        send_gotify "Jiuweihui: Firefox session file is stale" "$msg"
    fi

    #=============================================================================================================================================
    # Retention
    #=============================================================================================================================================
    #Remove .jsonlz4 session copies older than the retention window (tab lists are kept):
    if [ "$SESSION_RETENTION_DAYS" -gt 0 ]; then
        find "$BACKUP_ROOT" -type f -name '*_firefox-session.jsonlz4' -mmin +$((SESSION_RETENTION_DAYS * 1440)) -printf 'Pruning %p\n' -delete
    fi
}

#=================================================================================================================================================
# Bookmark backup
#=================================================================================================================================================
bookmark_backup() {
    command -v python3 > /dev/null || fail "python3 is not installed"
    [ -n "$PROFILE_DIR" ] || PROFILE_DIR="$(resolve_profile)"
    [ -d "$PROFILE_DIR" ] || fail "Profile folder not found: $PROFILE_DIR"

    local month_dir html_file native_file work_dir result="" try name native native_text
    month_dir="$BOOKMARK_ROOT/$MONTH_PATH"
    mkdir -p "$month_dir"
    html_file="$month_dir/${STAMP}_firefox-bookmarks.html"
    native_file="$month_dir/${STAMP}_firefox-bookmarks.jsonlz4"

    #1) Current bookmarks: copy places.sqlite (+ its -wal journal, which holds the newest changes) into a private work folder, then read
    #the copy, so Firefox's own database is never touched. Retry in case Firefox was mid-write while the copy was taken:
    [ -f "$PROFILE_DIR/places.sqlite" ] || fail "$PROFILE_DIR/places.sqlite not found"
    work_dir="$BOOKMARK_ROOT/_work"
    for try in 1 2 3; do
        rm -rf "$work_dir"
        mkdir -p "$work_dir"
        for name in places.sqlite places.sqlite-wal; do
            if [ -f "$PROFILE_DIR/$name" ]; then cp -f "$PROFILE_DIR/$name" "$work_dir/$name"; fi
        done
        if result="$(python3 -c "$PY_HELPER" bookmarks "$work_dir/places.sqlite" "$html_file" "$NOW_TEXT" "$HOST_NAME" 2> "$work_dir/err")"; then
            break
        fi
        echo "places.sqlite (attempt $try): $(grep '^ERROR: ' "$work_dir/err" | tail -n 1 | cut -c 8-)" >> "$TRIED_FILE"
        result=""
        sleep 2
    done
    rm -rf "$work_dir"
    [ -n "$result" ] || fail "Could not read bookmarks from places.sqlite. $(paste -sd '|' "$TRIED_FILE" | sed 's/|/ | /g')"

    local count folders
    IFS='|' read -r _ count folders <<< "$result"

    #2) Firefox's own newest automatic bookmark backup (native restore format), copied byte for byte:
    native="$(find "$PROFILE_DIR/bookmarkbackups" -maxdepth 1 -type f -name 'bookmarks-*.jsonlz4' -printf '%T@\t%p\n' 2> /dev/null | sort -rn | head -n 1 | cut -f 2-)"
    native_text="no automatic Firefox bookmark backup found"
    if [ -n "$native" ]; then
        cp -f "$native" "$native_file"
        native_text="native copy of $(basename "$native") (made $(date -d "@$(mtime "$native")" '+%Y-%m-%d %H:%M'))"
    fi
    echo "$(date '+%Y-%m-%d %H:%M:%S') Bookmarks OK: $count bookmarks in $folders folders -> $html_file; $native_text"
}

#=================================================================================================================================================
# Main
#=================================================================================================================================================
#Resolve the profile once up front so failure logs can name it (each part resolves it again, and fails properly, if this did not work):
[ -n "$PROFILE_DIR" ] || PROFILE_DIR="$(resolve_profile 2> /dev/null)" || PROFILE_DIR=""

run_part "tabs" "$BACKUP_ROOT" tab_snapshot "Tab snapshot"
run_part "bookmarks" "$BOOKMARK_ROOT" bookmark_backup "Bookmark backup"

if [ "$RUN_FAILED" = "1" ]; then exit 1; else exit 0; fi
