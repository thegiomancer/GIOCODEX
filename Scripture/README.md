# [Chapter 3: Scripture](.)
Incantations crafted and written into these pages may be read to expedite manual invocation of individual fragments of Giomancy.
Different schools of Giomancy have their own sections.

## [Section 1: Python](Python)  

### [GIOLED](Scripture/Python/GIOLED.py)
* This is a multi-purpose Python script to control an LED strip (WS2812B) ran off a Raspberry Pi via GPIO pins
  * If ran with a single argument of a color name, it changes the LED strip to that color
  * If ran with no arguments, it pings a host and changes to green or red to indicate uptime
  * The script can easily be called from a cron job that runs every minute to act as an interage outage detector
     * A cool use-case is for LED strip lights in a server rack.
* Examples:

          sudo python GIOLED.py purple
          sudo python GIOLED.py
          * * * * * root python /home/user/Desktop/GIOLED.py

### [GioRenamer](Scripture/Python/GioRenamer.py)
* This is a Python script which renames all files in the local directory to end with a specified filetype ending, doing nothing if already having the correct file type
  * The script expects a single parameter of filetype extension to be renamed to which could be supplied with or without a period
* Example:

          sudo python GioRenamer.py jpg
          

### [chaoscontrolmon](Python/chaoscontrolmon.py)
* This is a Python script which monitors a local disk's SMART data on Windows or Linux and sends a Gotify notification when it changes
  * It reads the disk with smartctl first and, on Windows, falls back to CrystalDiskInfo if smartctl cannot read it
  * The notification names the disk and host and lists the model, serial, size, old and new health, and each SMART value that changed
  * If the disk cannot be read or the script hits an error, it sends a failure notification with the reason instead
  * Without Administrator or root rights it runs itself again with them (UAC prompt or sudo), so schedule it with those rights already
  * It uses the same layout and snapshot files as the PowerShell and Bash versions, so schedule only one of them per machine
* Examples:

          sudo python3 chaoscontrolmon.py /dev/sda
          python chaoscontrolmon.py 1
          0 * * * * root python3 /home/user/chaoscontrolmon.py /dev/nvme0n1

<br>

## [Section 2: Batch](Batch)  

### [fileSizeCompare](Scripture/Batch/fileSizeCompare.bat)
* This is a Batch script which prints a list of file names in a directory and all contained subdirectories which have identical file sizes to other files in those directories/subdirectories so essentially a deduplication discovery

<br>

## [Section 3: Bash](Bash)  

### [rsync](Bash/rsync.sh)
* Pre-populated rsync for syncing stuff between servers

### [chaoscontrolmon](Bash/chaoscontrolmon.sh)
* This is a Bash script which monitors a local disk's SMART data with smartctl on Linux and sends a Gotify notification when it changes
  * It expects a single argument of the device to monitor and auto-detects one (NVMe, then SATA SSD, then HDD) if none is given
  * The notification names the disk and host and lists the model, serial, size, old and new health, and each SMART value that changed
  * Warnings smartctl reports in its exit status (disk failing, attributes at or below threshold, logged errors) are tracked as well
  * If the disk cannot be read or the script hits an error, it sends a failure notification with the reason instead
  * It needs smartmontools and root, so it is best called from root's cron
* Examples:

          sudo bash chaoscontrolmon.sh /dev/sda
          0 * * * * root /home/user/chaoscontrolmon.sh /dev/nvme0n1

### [jiuweihui](Bash/jiuweihui.sh)
* This is a Bash script which takes a daily snapshot of every open Firefox tab and a backup of the Firefox bookmarks on Linux, so a bad session restore or lost bookmarks can be recovered from later
  * It is the Linux version of the PowerShell jiuweihui and writes the same files in the same year/month folder layout
  * Each run saves a copy of Firefox's session file (restorable into Firefox) and a tab list as text and as HTML with clickable links, including recently closed tabs and windows
  * It also saves the current bookmarks as a standard bookmarks HTML file and copies Firefox's newest automatic bookmark backup
  * It only reads Firefox's files and never touches Firefox or its profile; the profile is found from profiles.ini (regular, Snap or Flatpak installs)
  * If Firefox is running and its history is more than 2 hours newer than its session file, it sends a Gotify notification, because tabs opened since then would be lost on a crash or bad restore
  * If the tab snapshot or the bookmark backup fails, it writes a FAILED log next to the backups and sends a failure notification with the reason
  * It needs python3 (standard library only), curl and pgrep, runs as the Firefox user (not root), and keeps session copies for 90 days
* Examples:

          bash jiuweihui.sh
          bash jiuweihui.sh --profile /home/user/.mozilla/firefox/abcd1234.default-release
          0 12 * * * /home/user/jiuweihui.sh > "/home/user/Backups/Firefox/Firefox Tab Backups/debug.log" 2>&1

### [gpuHealthMonitor-Gotify](Bash/gpuHealthMonitor-Gotify.sh)
* This is a Bash script which watches an NVIDIA or AMD GPU on Linux for hardware and driver trouble and sends a Gotify notification when something shows up, since GPUs have no smartctl
  * It finds the GPUs itself on the PCI bus (GPU_VENDOR="auto"), so the same script keeps working when an NVIDIA card is swapped for an AMD one or back
  * It alerts when a GPU stops answering: none found on the PCI bus, one that has fallen off the bus, nvidia-smi failing, or an AMD card that is not running on the amdgpu driver
  * It reports new driver error lines from the kernel log with the time each happened: NVIDIA Xid codes and "fallen off the bus", and amdgpu ring timeouts, GPU resets, "device wedged", page faults and RAS errors; memory related ones (for example Xid 48, 63, 64 or an amdgpu "umc block" error) get their own title
  * It reports the memory error counters on every run while any is above 0: NVIDIA ECC, remapped row and retired page counters, and AMD RAS error counters and retired VRAM pages where the driver offers them
  * It saves nothing: each run reports the driver errors of the last WINDOW_HOURS (8 by default), so the schedule must match WINDOW_HOURS, the same way as btrfsPoolMonitor-Gotify
  * It stays silent when nothing is found, except once a week: the scheduled run on Tuesday between 08:00 and 16:00 sends a "weekly OK" with each GPU's status and a count of the last 7 days of driver errors (WEEKLY_DAY and WEEKLY_HOUR change it, WEEKLY_DAY="" turns it off)
  * The header records why ECC was left off on the card it was written for, what that gives up, and how to turn ECC on or off
  * Set the Gotify base URL and app token at the top; it needs curl, GNU date, grep, sed, od and gawk or mawk, plus nvidia-smi for an NVIDIA card (an AMD card needs only the amdgpu driver, no ROCm tools), and runs as root
  * Run it every 8 hours (cron or the Unraid User Scripts plugin with the custom schedule below); once a day also works with WINDOW_HOURS=24 and a daily schedule such as 0 7 * * *
* Examples:

          sudo bash gpuHealthMonitor-Gotify.sh
          GHM_DRY_RUN=1 bash gpuHealthMonitor-Gotify.sh
          0 */8 * * * root /home/user/gpuHealthMonitor-Gotify.sh

### [paseoLaunchHotkeyScript](Bash/paseoLaunchHotkeyScript.sh)
* This is a Bash script which lets one key toggle the Paseo desktop app on KDE Plasma 5 (X11), the way a drop-down terminal like Yakuake works
  * If Paseo has no window it launches it, if Paseo is focused it minimizes it, and otherwise it restores Paseo and brings it to the front
  * It stops the key from opening a new copy of Paseo on every press, which is what a plain launch shortcut does
  * It finds the window by its class among the windows KWin manages, including minimized ones
  * Minimizing and raising are done by a small one-off KWin script sent over D-Bus, so nothing extra (xdotool, wmctrl) has to be installed
  * If Paseo is running with no window (for example hidden in the tray) it shows a popup instead of starting a second copy
  * The Paseo launcher, process and window class are variables at the top; the header explains how to look them up with xprop
  * It needs xprop, dbus-send and pgrep, and was tested on Debian 12 with Plasma 5.27; Plasma 6 changed KWin's script API, so it needs edits there
  * Bind it in System Settings > Shortcuts > Add New > Command or Script, and remove any shortcut that launches Paseo directly
* Example:

          bash paseoLaunchHotkeyScript.sh

### [PAMLoginNotifier-Gotify](Bash/PAMLoginNotifier-Gotify.sh)
* This is a Bash script which sends a Gotify notification whenever an SSH session starts and another when it ends, so the notifications show who was logged in and when
  * PAM runs it for every SSH session, so it also reports single commands, scp/sftp and tunnels, which a /etc/profile.d login script never sees and a client can skip
  * The login notification lists the user, host, server address and port, client address and port, time, and whether a terminal was used
  * The logout notification is sent on logout, exit or a dropped connection (once sshd notices it) and adds how long the session lasted
  * Every notification also lists the SSH sessions open right now, and a login and its logout share the same client port, so they can be paired up
  * Failed logins send nothing, and the script is added to PAM as optional, so a failure in it can never block a login
  * Set the Gotify base URL and app token at the top, make it root-only (chmod 700), then add one line to /etc/pam.d/sshd; it needs curl and ps and runs as root
  * It replaces sshNotify-Gotify, which only reported interactive logins; retire that one so logins are not reported twice
* Examples:

          session optional pam_exec.so quiet /srv/scripts/PAMLoginNotifier-Gotify.sh
          sudo PAM_SERVICE=sshd PAM_TYPE=open_session PAM_USER=test PAM_RHOST=192.0.2.1 /srv/scripts/PAMLoginNotifier-Gotify.sh

### [btrfsPoolMonitor-Gotify](Bash/btrfsPoolMonitor-Gotify.sh)
* This is a Bash script which watches a btrfs pool on Unraid (or any Linux host) and sends a Gotify notification about pool errors and when a scrub or balance finishes, since Unraid only notifies about the array and parity checks
  * On every run it reports problems for as long as they last: a missing pool device, device error counters above 0, a last scrub that could not fix errors or did not finish, a paused or failed balance, and a last scrub or parity check older than 6 months
  * It also reports what happened since the last run, each with its time: a scrub that finished (with its duration and what it found and fixed), a balance that started, finished, paused or was canceled, and BTRFS errors in the kernel log such as "csum failed" and "parent transid verify failed", counted by kind with the first lines
  * It is silent when there is nothing to report, except once a week: the scheduled run on Tuesday between 08:00 and 16:00 sends a "weekly OK" with the status summary and a count of the last 7 days of BTRFS errors and balance messages (WEEKLY_DAY and WEEKLY_HOUR change it, WEEKLY_DAY="" turns it off)
  * Every message is sent with the Gotify app's default priority
  * Set the Gotify base URL, app token and the pool's mount path at the top; it needs btrfs-progs, curl, GNU date and gawk or mawk, and runs as root
  * Run it every 8 hours (cron or the Unraid User Scripts plugin with the custom schedule below); if the schedule changes, change WINDOW_HOURS to match
  * It saves nothing between runs (no state files), so it can also be ran by hand at any time; it then shows the last 8 hours too
* Examples:

          sudo bash btrfsPoolMonitor-Gotify.sh
          BPM_DRY_RUN=1 bash btrfsPoolMonitor-Gotify.sh
          0 */8 * * * root /home/user/btrfsPoolMonitor-Gotify.sh

### [HighSustCPUAlert-Gotify](Bash/HighSustCPUAlert-Gotify.sh)
* This is a Bash script which sends a Gotify notification when a Linux host's CPU stays busy for several minutes in a row, and one more when it is back to normal, so an overload can be looked at while it is still happening
  * Every run it measures how busy the CPU was since the previous run from /proc/stat; steal time counts as busy, because a throttled shared-core cloud VM is exactly when sites slow down
  * It alerts after 5 runs in a row at or above 90% (both set at the top), repeats at most every 30 minutes while it stays busy, and sends one "back to normal" message when it drops
  * The alert lists the load, available memory, swap in use and the top 5 processes by CPU
  * Set the Gotify base URL and app token at the top and make it root-only (chmod 700); it needs curl, procps and logger, keeps its state in /var/lib/highsustcpualert, and sends the token in a header so it never shows in the process list
  * Run it every minute as root from a systemd timer (example units in the script header; set SuccessExitStatus=1, because exit 1 means an alert was sent) or from cron
  * HSCA_DRY_RUN=1 prints the message instead of sending it, working on a copy of the state so the real alerts are not affected; HSCA_BUSY_PCT=0 HSCA_BUSY_MINUTES=1 makes the second run alert, for a test
* Examples:

          sudo /srv/scripts/HighSustCPUAlert-Gotify.sh
          sudo HSCA_DRY_RUN=1 HSCA_BUSY_PCT=0 HSCA_BUSY_MINUTES=1 /srv/scripts/HighSustCPUAlert-Gotify.sh
          * * * * * root /srv/scripts/HighSustCPUAlert-Gotify.sh

### [SusMon-Gotify](Bash/SusMon-Gotify.sh)
* This is a Bash script which sends a Gotify notification when something changes on a Linux web server that could mean an intruder or a risky change
  * Every run it takes a snapshot and compares it with the previous run: accounts with a login shell or uid 0, members of admin groups (sudo, docker, adm and others), SSH keys allowed to log in, SSH and PAM settings, WordPress administrators, PHP files in upload folders, backup/dump/archive/config copies left in web roots, every WordPress PHP file (core, plugins, themes), cron files, systemd services and timers, listening ports and Docker containers
  * Any difference is sent once as a short diff (changed WordPress files are listed as new, changed or removed), and the full diff is kept in /var/lib/susmon/history
  * The snapshot holds names, fingerprints and hashes only, no file contents or secrets; changes made on purpose, such as a WordPress update, are reported too, so the title says "check it was you"
  * Set the Gotify base URL, app token, web roots, WordPress folder and (optionally) the WordPress database at the top, and make it root-only (chmod 700); it needs curl, ssh-keygen, ss and logger, and uses mariadb and docker when present
  * Run it every hour as root from a systemd timer (example units in the script header; set SuccessExitStatus=1, because exit 1 means an alert was sent) or from cron; the first run only records a starting point
  * SUSMON_DRY_RUN=1 prints the message instead of sending it, working on a copy of the state so the real alerts are not affected
* Examples:

          sudo /srv/scripts/SusMon-Gotify.sh
          sudo SUSMON_DRY_RUN=1 /srv/scripts/SusMon-Gotify.sh
          0 * * * * root /srv/scripts/SusMon-Gotify.sh

<br>

## [Section 4: JavaScript](JavaScript)  

### [PullContent](Scripture/JavaScript/PullContent.js)
* This is an HTML and JavaScript code snipped which pulls content from an external file and embeds it in the page

### [LastUpdatedJSDate](Scripture/JavaScript/LastUpdatedJSDate.js)
* This is an HTML and JavaScript code snippet which pulls the last updated date of an external file and embeds it in the page

<br>

## [Section 5: Windows CMD](CMD)  

### [Robocopy](Scripture/CMD/Robocopy.cmd)
* Windows CLI using robocopy to selectively sync files between drives and NAS on Windows
   * The parameters have been optimized for best compatibility with Windows 7 and Unraid which handle attribute and security issues

<br>

## [Section 6: PowerShell](PowerShell)  

### [chaoscontrolmon](PowerShell/chaoscontrolmon.ps1)
* This is a PowerShell script which monitors a local disk's SMART data on Windows and sends a Gotify notification when it changes
  * It reads the disk with smartctl first and falls back to CrystalDiskInfo if smartctl is not installed or cannot read it (for example behind an Intel RST/VMD or RAID controller)
  * With no arguments it auto-detects the disk; -Device takes a smartctl device and -DiskNumber a CrystalDiskInfo disk number
  * The notification names the disk (its device path, e.g. `/dev/sda` or `\\.\PHYSICALDRIVE0`) and host and lists the model, serial, size, old and new health, and each SMART value that changed
  * With smartctl, warnings it reports in its exit status (disk failing, attributes at or below threshold, logged errors) are tracked as well
  * If the disk cannot be read or the script hits an error, it sends a failure notification with the reason instead
  * smartctl and CrystalDiskInfo need Administrator rights, so run it from Task Scheduler with "Run with highest privileges"
* Examples:

          powershell.exe -ExecutionPolicy Bypass -File C:\Scripts\chaoscontrolmon.ps1
          powershell.exe -ExecutionPolicy Bypass -File C:\Scripts\chaoscontrolmon.ps1 -Device /dev/sdb
          powershell.exe -ExecutionPolicy Bypass -File C:\Scripts\chaoscontrolmon.ps1 -DiskNumber 2

### [jiuweihui](PowerShell/jiuweihui.ps1)
* This is a PowerShell script which takes a daily snapshot of every open Firefox tab and a backup of the Firefox bookmarks on Windows, so a bad session restore or lost bookmarks can be recovered from later
  * Each run saves a copy of Firefox's session file (restorable into Firefox) and a tab list as text and as HTML with clickable links, including recently closed tabs and windows
  * It also saves the current bookmarks as a standard bookmarks HTML file (read with Windows' built-in SQLite, so nothing to install) and copies Firefox's newest automatic bookmark backup
  * It only reads Firefox's files and never touches Firefox or its profile; the profile is found from profiles.ini
  * If Firefox is running and its history is more than 2 hours newer than its session file, it sends a Gotify notification, because tabs opened since then would be lost on a crash or bad restore
  * If the tab snapshot or the bookmark backup fails, it writes a FAILED log next to the backups and sends a failure notification with the reason
  * It needs no Administrator rights; run it from Task Scheduler as the Firefox user, daily, with "Run task as soon as possible after a scheduled start is missed"
  * Session copies are kept for 90 days; tab lists and bookmark backups are kept forever
  * The header of the script explains how to restore tabs and bookmarks from the backups
* Examples:

          powershell.exe -ExecutionPolicy Bypass -File C:\Scripts\jiuweihui.ps1
          powershell.exe -ExecutionPolicy Bypass -File C:\Scripts\jiuweihui.ps1 -StaleHours 4
          powershell.exe -ExecutionPolicy Bypass -File C:\Scripts\jiuweihui.ps1 -ProfileDir "$env:APPDATA\Mozilla\Firefox\Profiles\abcd1234.default-release"
