#!/usr/bin/env python3
#=================================================================================================================================================
# chaoscontrolmon.py
#=================================================================================================================================================
# Disk health monitor for Windows and Linux.
# Reads SMART data with smartctl (smartmontools) first. On Windows, if smartctl is missing or cannot read the disk, it falls back to
# CrystalDiskInfo (DiskInfo64.exe /CopyExit).
# Compares the data against the last run and sends a Gotify notification via curl if anything changed.
# Uses only the Python standard library (no pip dependencies). Requires Python 3.6+ and curl.
#
# The notifications use the same layout as chaoscontrolmon.ps1 and chaoscontrolmon.sh:
#   When the disk changes:
#     Title:   Disk <device path> changed for <hostname>
#     Message: Device, Model, Serial, Size, Health (old -> new), then each changed SMART attribute (old -> new).
#   When the script fails (on every failed run):
#     Title:   Disk <device path> check failed for <hostname>
#     Message: Device, then the reason for the failure.
# With smartctl, Health is the PASSED/FAILED result, plus a CrystalDiskInfo-style percentage for NVMe disks (100 minus "Percentage Used").
# Warnings smartctl reports in its exit status (disk failing, attributes at or below threshold, errors in the device or self-test logs)
# are tracked as "smartctl warnings", so they are reported when they appear or change.
# With CrystalDiskInfo, Health is its Health Status, e.g. "Good (59 %)".
# The snapshot is only updated after Gotify accepts the notification, so a change is reported again on the next run if sending fails.
#
# Admin rights:
#   smartctl needs Administrator rights on Windows and root on Linux to open a disk, and CrystalDiskInfo always needs Administrator rights.
#   If the script runs without them and smartctl cannot read the disk, it runs itself again with them before falling back:
#     Windows: through a UAC prompt (one prompt covers both smartctl and CrystalDiskInfo).
#     Linux:   through sudo, without a password if sudoers allows it, otherwise asking for the password when run from a terminal.
#   For scheduled runs, start the script with those rights already (Task Scheduler "Run with highest privileges", or root's crontab),
#   because nobody is there to answer a prompt. --no-elevate turns the retry off.
#
# Usage:
#   python chaoscontrolmon.py                 # auto-detect the disk
#   python chaoscontrolmon.py /dev/sda        # smartctl device (Linux, or Windows with smartmontools)
#   python chaoscontrolmon.py 2               # CrystalDiskInfo disk 2 (Windows; skips smartctl, as the old Windows-only version did)
#   python chaoscontrolmon.py --cdi-disk 2    # CrystalDiskInfo disk 2 if the script falls back to CrystalDiskInfo
#
# Scheduling:
#   Linux:   run as root from cron, e.g. '0 * * * * /usr/bin/python3 /path/to/chaoscontrolmon.py /dev/sda'
#   Windows: run as Administrator from Task Scheduler, e.g. 'python.exe C:\Storage\Scripts\chaoscontrolmon.py'
#   On Windows, schedule either this script or chaoscontrolmon.ps1, not both: they share the same snapshot files.
#
# Testing options (not needed for normal use):
#   --data-dir <folder>    Keep snapshots in another folder.
#   --smartctl <command>   Run another smartctl program.
#   --cdi-report <file>    Parse an existing CrystalDiskInfo report instead of running CrystalDiskInfo.
#   --source smartctl|cdi  Use only that source.
#   --dry-run              Print the notifications instead of sending them.
#   --no-elevate           Do not run again with admin or root rights.
#=================================================================================================================================================

import argparse
import os
import re
import shutil
import socket
import subprocess
import sys
import time
from pathlib import Path

#=================================================================================================================================================
# Variables
#=================================================================================================================================================
IS_WINDOWS = os.name == "nt"

#This is the directory which saved snapshots are placed for comparison (the same folders the .ps1 and .sh versions use):
if IS_WINDOWS:
    DEFAULT_DATA_DIR = Path(os.environ.get("PROGRAMDATA", "C:\\ProgramData")) / "chaoscontrolmon"
else:
    DEFAULT_DATA_DIR = Path("/var/lib/chaoscontrolmon")

#smartctl locations to try when it is not on the PATH:
SMARTCTL_FALLBACKS = ["C:\\Program Files\\smartmontools\\bin\\smartctl.exe", "/usr/sbin/smartctl", "/usr/local/sbin/smartctl"]

#CrystalDiskInfo install path:
CDI_PATH = Path("C:\\Program Files\\CrystalDiskInfo")
#CrystalDiskInfo CLI executable:
CDI_EXE = CDI_PATH / "DiskInfo64.exe"
#CrystalDiskInfo output file (generated by /CopyExit):
CDI_REPORT = CDI_PATH / "DiskInfo.txt"

#Gotify base URL:
GOTIFY_URL = "notify.domain.com"
#Gotify token:
GOTIFY_TOKEN = "H4HG0771M"

#Hostname of this computer, shown in the notification title:
HOST_NAME = socket.gethostname()

#SMART attributes to monitor (case-insensitive). smartctl names use underscores for ATA/SATA disks; CrystalDiskInfo names use spaces:
WATCH_ATTRS = [
    #smartctl names:
    "Uncorrectable_Sector_Ct",
    "Wear_Leveling_Count",
    "SSD_Life_Left",
    "Percent_Lifetime_Remain",
    "UDMA_CRC_Error_Count",
    "Media_Wearout_Indicator",
    "Reallocated_Sector_Ct",
    "Reported_Uncorrect",
    "Current_Pending_Sector",
    "Offline_Uncorrectable",
    #CrystalDiskInfo names:
    "Uncorrectable Sector Count",
    "Wear Leveling Count",
    "SSD Life Left",
    "Percent Lifetime Remain",
    "Ultra DMA CRC Error Count",
    "Media Wearout Indicator",
    "Reallocated Sector Count",
    "Reallocated Sectors Count",
    "Reported Uncorrectable Errors",
    "Current Pending Sector Count",
    "Offline Uncorrectable",
    #NVMe names (the same in both):
    "Percentage Used",
    "Media and Data Integrity Errors",
    "Critical Warning",
    "Available Spare",
]
WATCH_RE = re.compile("|".join(re.escape(a) for a in WATCH_ATTRS), re.IGNORECASE)

#smartctl exit status bits 2 to 7 are warnings about the disk (bits 0 and 1 mean smartctl could not run or open the disk):
SMARTCTL_WARNING_BITS = [
    (4, "a SMART command failed or returned a checksum error"),
    (8, "SMART status is DISK FAILING"),
    (16, "prefail attributes are at or below threshold"),
    (32, "attributes were at or below threshold in the past"),
    (64, "the device error log has errors"),
    (128, "the self-test log has errors"),
]

#Reasons why reading the disk failed, collected for the failure notification:
REASONS = []


#=================================================================================================================================================
# Shared helpers
#=================================================================================================================================================
class DiskReading:
    """One disk's details and its watched SMART attributes, from either source."""

    def __init__(self):
        self.device_label = ""  #Shown in the title, e.g. /dev/sda or \\.\PHYSICALDRIVE0 or 1
        self.device_line = ""   #Shown on the Device line of the message
        self.state_name = ""    #Snapshot file name, e.g. sda.state.txt or disk1.state.txt
        self.model = ""
        self.serial = ""
        self.size = ""
        self.health = ""
        self.attrs = []         #List of (name, value) in report order


class DeviceName:
    """How the disk is named in a failure notification, updated as the script learns more."""

    def __init__(self):
        self.label = "(not detected)"
        self.line = "(not detected)"


def note(reason):
    """Print a reason the disk could not be read and keep it for the failure notification."""
    print(reason)
    REASONS.append(reason)


def run(cmd, **kwargs):
    """Run a command and return (exit code, text output); (None, error text) if it cannot be started."""
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **kwargs)
    except OSError as e:
        return None, str(e)
    return p.returncode, p.stdout.decode("utf-8", errors="replace")


def last_line(text):
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    return lines[-1] if lines else "(no output)"


def bracket_or_text(text):
    """Return the part in square brackets, e.g. '1.00 TB' from '1,000,204,886,016 bytes [1.00 TB]'."""
    m = re.search(r"\[([^\]]*)\]", text)
    return m.group(1) if m else text.strip()


#=================================================================================================================================================
# Notifications
#=================================================================================================================================================
def send_gotify(title, message, dry_run):
    """Send a Gotify notification. Returns True if Gotify accepted it.
    --form-string sends the text as-is, so characters like @ < ; in it are not treated specially."""
    if dry_run:
        print("TITLE: " + title)
        print(message)
        return True
    code, _ = run(["curl", "-X", "POST", "-fs", "-o", os.devnull, "--retry", "1",
                   "https://{}/message?token={}".format(GOTIFY_URL, GOTIFY_TOKEN),
                   "--form-string", "title=" + title, "--form-string", "message=" + message])
    return code == 0


def send_failure(device, reason, dry_run):
    """Report a failure to Gotify with the reason. Returns the exit code 1."""
    if not is_admin():
        reason += "\n(The script is running without {} rights.)".format("Administrator" if IS_WINDOWS else "root")
    print("Chaoscontrolmon failed: " + reason)
    title = "Disk {} check failed for {}".format(device.label, HOST_NAME)
    message = "Device: {}\nReason: {}".format(device.line, reason)
    if not send_gotify(title, message, dry_run):
        print("The failure notification could not be sent to Gotify either.")
    return 1


#=================================================================================================================================================
# Admin rights
#=================================================================================================================================================
def is_admin():
    """True when running as Administrator (Windows) or root (Linux)."""
    if IS_WINDOWS:
        try:
            import ctypes
            return bool(ctypes.windll.shell32.IsUserAnAdmin())
        except Exception:
            return False
    return os.geteuid() == 0


def run_elevated(script_args):
    """Run this script again with admin or root rights, passing the same arguments plus --elevated-child.
    That copy sends its own notifications. Returns its exit code, or None if it could not be started
    (no sudo, password not given, or UAC prompt declined)."""
    child_args = [os.path.abspath(__file__)] + script_args + ["--elevated-child"]
    if IS_WINDOWS:
        #The elevated copy runs in its own hidden window, so it writes its output to a file that is printed here afterwards:
        import tempfile
        fd, out_file = tempfile.mkstemp(prefix="chaoscontrolmon_", suffix=".log")
        os.close(fd)
        child_args += ["--output-file", out_file]
        arg_line = subprocess.list2cmdline(child_args).replace("'", "''")
        exe = sys.executable.replace("'", "''")
        cwd = os.getcwd().replace("'", "''")
        #Start in the same folder so relative paths in the arguments still work.
        #1223 is the Windows code for "the operation was cancelled by the user" (UAC prompt declined):
        ps = ("try {{ $p = Start-Process -FilePath '{}' -ArgumentList '{}' -WorkingDirectory '{}' -Verb RunAs -WindowStyle Hidden -Wait -PassThru; "
              "exit $p.ExitCode }} catch {{ exit 1223 }}").format(exe, arg_line, cwd)
        print("Asking for Administrator rights (UAC prompt)...")
        code, _ = run(["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps])
        try:
            output = Path(out_file).read_text(encoding="utf-8", errors="replace")
            os.remove(out_file)
        except OSError:
            output = ""
        if code is None or code == 1223:
            note("Administrator rights were not granted (the UAC prompt was declined or could not be shown).")
            return None
        print(output, end="")
        return code
    #Linux: sudo without a password if sudoers allows it, otherwise ask for the password when there is a terminal to ask on:
    if not shutil.which("sudo"):
        note("sudo was not found, so smartctl could not be retried as root.")
        return None
    cmd = [sys.executable] + child_args
    if subprocess.run(["sudo", "-n", "true"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
        return subprocess.run(["sudo", "-n"] + cmd).returncode
    if sys.stdin.isatty():
        print("Asking for root rights (sudo)...")
        if subprocess.run(["sudo", "-v"]).returncode == 0:
            return subprocess.run(["sudo"] + cmd).returncode
    note("Root rights were not granted (sudo needs a password and there is no terminal to ask on, or the password was not given).")
    return None


#=================================================================================================================================================
# smartctl
#=================================================================================================================================================
def find_smartctl(override):
    if override:
        return override
    found = shutil.which("smartctl")
    if found:
        return found
    for path in SMARTCTL_FALLBACKS:
        if os.path.exists(path):
            return path
    return None


def autodetect_linux_device():
    """Same order as chaoscontrolmon.sh: NVMe, then SATA SSD, then any SATA disk, then /dev/sda."""
    code, out = run(["lsblk", "-dno", "NAME,TRAN"])
    rows = [line.split() for line in out.splitlines() if len(line.split()) == 2] if code == 0 else []
    for name, tran in rows:
        if tran == "nvme":
            return "/dev/" + name
    for name, tran in rows:
        if tran == "sata":
            try:
                if Path("/sys/block/{}/queue/rotational".format(name)).read_text().strip() == "0":
                    return "/dev/" + name
            except OSError:
                pass
    for name, tran in rows:
        if tran == "sata":
            return "/dev/" + name
    return "/dev/sda"


def autodetect_smartctl_device(smartctl):
    """On Windows, use the first device 'smartctl --scan' lists."""
    code, out = run([smartctl, "--scan"])
    for line in out.splitlines():
        if line.startswith("/dev/"):
            return line.split()[0]
    return None


def parse_smartctl(text, device):
    """Parse 'smartctl -a' output. Returns None if it holds no SMART data."""
    r = DiskReading()
    r.device_label = device
    r.device_line = device
    r.state_name = "{}.state.txt".format(os.path.basename(device))
    percentage_used = None
    for line in text.splitlines():
        low = line.lower()
        value = line.split(":", 1)[1].strip() if ":" in line else ""
        if not r.model and re.match(r"(model number|device model|product):", low):
            r.model = value
        elif not r.serial and low.startswith("serial number:"):
            r.serial = value
        elif low.startswith("total nvm capacity:") or low.startswith("user capacity:"):
            r.size = bracket_or_text(value)
        elif not r.size and low.startswith("namespace 1 size/capacity:"):
            r.size = bracket_or_text(value)
        elif low.startswith("smart overall-health self-assessment test result:") or low.startswith("smart health status:"):
            r.health = value
        else:
            f = line.split()
            #ATA/SATA attribute row, e.g. "  5 Reallocated_Sector_Ct 0x0033 100 100 010 Pre-fail Always - 0", shown as "100 (raw 0)":
            if len(f) >= 10 and f[0].isdigit() and re.match(r"0x[0-9a-fA-F]+$", f[2]):
                if WATCH_RE.search(f[1]):
                    r.attrs.append((f[1], "{} (raw {})".format(int(f[3]), " ".join(f[9:]))))
            #NVMe line, e.g. "Percentage Used: 41%", shown as "41" (percent signs dropped, hex such as 0x00 shown as decimal):
            elif ":" in line and not line[:1].isspace():
                name = line.split(":", 1)[0].strip()
                if WATCH_RE.search(name):
                    v = value
                    if v.endswith("%"):
                        v = v[:-1]
                    if re.match(r"0x[0-9a-fA-F]+$", v):
                        v = str(int(v, 16))
                    r.attrs.append((name, v))
                    if name.lower() == "percentage used" and v.isdigit():
                        percentage_used = int(v)
    if not r.health and not r.attrs:
        return None
    #CrystalDiskInfo-style health percentage for NVMe disks: 100 minus Percentage Used (never below 0):
    if r.health and percentage_used is not None:
        r.health = "{} ({} %)".format(r.health, max(0, 100 - percentage_used))
    return r


def read_smartctl(smartctl, device):
    code, out = run([smartctl, "-a", device])
    if code is None:
        note("smartctl could not be started ({}): {}".format(smartctl, out))
        return None
    #smartctl exit code bits 0 and 1 mean a command line error or that the device could not be opened:
    if code & 3:
        note("smartctl could not read {} (exit code {}): {}".format(device, code, last_line(out)))
        return None
    reading = parse_smartctl(out, device)
    if reading is None:
        note("smartctl returned no SMART health result or watched attributes for {} (exit code {}).".format(device, code))
        return None
    #Bits 2 to 7 are warnings about the disk, kept as one "smartctl warnings" value:
    warnings = [text for bit, text in SMARTCTL_WARNING_BITS if code & bit]
    if warnings:
        reading.attrs.append(("smartctl warnings", "; ".join(warnings)))
    return reading


#=================================================================================================================================================
# CrystalDiskInfo (Windows)
#=================================================================================================================================================
def cdi_sections(report_lines):
    """Split the report into {disk number: lines}.
    Disk sections start with a header like " (01) Samsung SSD 870 EVO 1TB" directly below a line of dashes.
    The Disk List near the top of the report uses the same "(01)" format but is not below a line of dashes, so it is skipped."""
    sections = {}
    current = None
    prev = ""
    for line in report_lines:
        m = re.match(r"^\s*\((\d+)\)\s+(.+)$", line)
        if m and re.match(r"^-{10,}\s*$", prev):
            current = int(m.group(1))
            sections[current] = []
        if current is not None:
            sections[current].append(line)
        prev = line
    return sections


def cdi_info(section, name):
    for line in section:
        m = re.match(r"^\s*" + re.escape(name) + r"\s*:\s*(.*)$", line)
        if m:
            return m.group(1).strip()
    return ""


def compare_key(text):
    return re.sub(r"[^A-Za-z0-9]", "", text or "").upper()


def windows_disk_drives():
    """List (DeviceID, Model, SerialNumber) for each disk from WMI."""
    script = "Get-WmiObject Win32_DiskDrive | ForEach-Object { $_.DeviceID + '|' + $_.Model + '|' + $_.SerialNumber }"
    code, out = run(["powershell.exe", "-NoProfile", "-Command", script])
    drives = []
    for line in out.splitlines():
        parts = line.strip().split("|")
        if len(parts) == 3:
            drives.append(tuple(parts))
    return drives


def device_path_for(model, serial, drives):
    """Find the Windows device path (e.g. \\\\.\\PHYSICALDRIVE0), first by serial number and then by model name."""
    skey = compare_key(serial)
    if skey:
        hits = [d for d in drives if compare_key(d[2]) == skey]
        if len(hits) == 1:
            return hits[0][0]
    mkey = compare_key(model)
    if mkey:
        hits = [d for d in drives if mkey in compare_key(d[1])]
        if len(hits) == 1:
            return hits[0][0]
    return ""


def read_cdi(disk_number, report_path, wanted_physical_drive):
    """Read one disk from CrystalDiskInfo. If wanted_physical_drive is set (from a smartctl device like /dev/sdb),
    use the CrystalDiskInfo disk that maps to that physical drive."""
    if report_path:
        report = Path(report_path)
        if not report.exists():
            note("The CrystalDiskInfo report {} does not exist.".format(report))
            return None
    else:
        if not CDI_EXE.exists():
            note("CrystalDiskInfo was not found at {}.".format(CDI_EXE))
            return None
        #Run CrystalDiskInfo CLI from its own directory to generate the report file, then wait briefly for it to be written:
        before = CDI_REPORT.stat().st_mtime if CDI_REPORT.exists() else None
        code, out = run([str(CDI_EXE), "/CopyExit"], cwd=str(CDI_PATH))
        if code is None:
            note("CrystalDiskInfo could not be started (it needs Administrator rights): {}".format(out))
            return None
        time.sleep(5)
        report = CDI_REPORT
        #If CrystalDiskInfo did not write a new report, the one on disk is old, so do not use it:
        if not report.exists() or report.stat().st_mtime == before:
            note("CrystalDiskInfo did not write a new report to {}.".format(report))
            return None
    sections = cdi_sections(report.read_text(encoding="utf-8", errors="replace").splitlines())
    drives = windows_disk_drives() if IS_WINDOWS else []
    paths = {n: device_path_for(cdi_info(s, "Model"), cdi_info(s, "Serial Number"), drives) for n, s in sections.items()}

    if wanted_physical_drive is not None:
        for n, p in paths.items():
            if p.upper() == "\\\\.\\PHYSICALDRIVE{}".format(wanted_physical_drive):
                disk_number = n
                break
    #If the specified disk is not in the report, fall back to disk 1:
    if disk_number not in sections:
        disk_number = 1
    if disk_number not in sections:
        note("Disk {} was not found in the CrystalDiskInfo report {}.".format(disk_number, report))
        return None

    section = sections[disk_number]
    r = DiskReading()
    path = paths.get(disk_number, "")
    r.device_label = path or str(disk_number)
    r.device_line = "{} (CrystalDiskInfo disk {})".format(path, disk_number) if path else "CrystalDiskInfo disk {}".format(disk_number)
    r.state_name = "disk{}.state.txt".format(disk_number)
    r.model = cdi_info(section, "Model")
    r.serial = cdi_info(section, "Serial Number")
    #Disk Size can carry extra figures in parentheses, e.g. "1000.2 GB (8.4/137.4/1000.2/1000.2)", so keep only the size itself:
    r.size = re.sub(r"\s*\(.*\)\s*$", "", cdi_info(section, "Disk Size"))
    r.health = cdi_info(section, "Health Status")
    for line in section:
        #ATA/SATA row, e.g. "05 100 100 _10 000000000000 Reallocated Sectors Count", shown as "100 (raw 0)":
        m = re.match(r"^([0-9A-F]{2})\s+([_0-9]{1,3})\s+([_0-9]{1,3})\s+([_0-9]{1,3})\s+([0-9A-F]{8,16})\s+(.+?)\s*$", line)
        if m:
            name, value = m.group(6), "{} (raw {})".format(int(m.group(2).replace("_", "") or "0"), int(m.group(5), 16))
        else:
            #NVMe row, e.g. "05 000000000029 Percentage Used", shown as "41":
            m = re.match(r"^([0-9A-F]{2})\s+([0-9A-F]{8,16})\s+(.+?)\s*$", line)
            if not m:
                continue
            name, value = m.group(3), str(int(m.group(2), 16))
        if WATCH_RE.search(name):
            r.attrs.append((name, value))
    return r


#=================================================================================================================================================
# Main
#=================================================================================================================================================
def check_disk(args, device_name):
    """Read the disk, compare it with the last snapshot and send a notification. Returns the exit code."""
    device = args.device
    cdi_disk = args.cdi_disk
    source = args.source
    #A plain number means a CrystalDiskInfo disk number, as in the old Windows-only version:
    if device.isdigit():
        cdi_disk = int(device)
        device = ""
        if source == "auto":
            source = "cdi"

    #SMART Data Collection: smartctl first, then CrystalDiskInfo on Windows:
    reading = None
    smartctl_tried = False
    if source in ("auto", "smartctl"):
        smartctl = find_smartctl(args.smartctl)
        if smartctl:
            if not device:
                device = autodetect_smartctl_device(smartctl) if IS_WINDOWS else autodetect_linux_device()
            if device:
                device_name.label = device_name.line = device
                smartctl_tried = True
                reading = read_smartctl(smartctl, device)
            else:
                note("smartctl did not find any disks.")
        else:
            note("smartctl was not found.")
    cdi_needs_admin = IS_WINDOWS and source in ("auto", "cdi") and not args.cdi_report

    #Without admin or root rights, run the whole script again with them: smartctl gets a second try, and CrystalDiskInfo can start.
    #That copy sends its own notifications, so its exit code is passed straight on:
    if reading is None and (smartctl_tried or cdi_needs_admin) and not is_admin() and not args.elevated_child and not args.no_elevate:
        code = run_elevated(sys.argv[1:])
        if code is not None:
            return code

    if reading is None and source in ("auto", "cdi") and (IS_WINDOWS or args.cdi_report):
        if source == "auto":
            print("Falling back to CrystalDiskInfo.")
        #If the smartctl device was /dev/sdX, look for the same physical drive (sda = PhysicalDrive0) in CrystalDiskInfo:
        wanted = None
        m = re.match(r"^/dev/sd([a-z])$", device or "")
        if cdi_disk is None and m:
            wanted = ord(m.group(1)) - ord("a")
        cdi_number = cdi_disk if cdi_disk is not None else 1
        if device_name.label == "(not detected)":
            device_name.label = str(cdi_number)
            device_name.line = "CrystalDiskInfo disk {}".format(cdi_number)
        else:
            device_name.line = "{} (CrystalDiskInfo disk {})".format(device_name.label, cdi_number)
        reading = read_cdi(cdi_number, args.cdi_report, wanted)
    if reading is None:
        #One reason per line when several sources were tried:
        return send_failure(device_name, "\n".join(REASONS) or "No SMART data could be read.", args.dry_run)
    device_name.label = reading.device_label
    device_name.line = reading.device_line

    #Current snapshot: the health status first, then the watched attributes (and any smartctl warnings):
    current = [("Health", reading.health)] + reading.attrs
    current_text = "\n".join("{}\t{}".format(k, v) for k, v in current) + "\n"

    data_dir = Path(args.data_dir)
    data_dir.mkdir(parents=True, exist_ok=True)
    state_file = data_dir / reading.state_name

    #If the snapshot file does not exist, this is identified as the first run so a snapshot is taken and the script exits:
    if not state_file.exists():
        state_file.write_text(current_text, encoding="utf-8")
        print("First run complete. Baseline saved to {}.".format(state_file))
        return 0

    #Comparison and Notification
    previous = []
    #utf-8-sig also reads snapshots written by the PowerShell version, which start with a byte order mark:
    for line in state_file.read_text(encoding="utf-8-sig").splitlines():
        if "\t" in line:
            previous.append(tuple(line.split("\t", 1)))
    prev = dict(previous)
    cur = dict(current)

    #List every watched attribute whose value changed, appeared, or disappeared:
    changes = []
    for name, value in reading.attrs:
        if name not in prev:
            changes.append("{}: (none) -> {}".format(name, value))
        elif prev[name] != value:
            changes.append("{}: {} -> {}".format(name, prev[name], value))
    for name, value in previous:
        if name != "Health" and name not in cur:
            changes.append("{}: {} -> (none)".format(name, value))

    prev_health = prev.get("Health", "")
    health_changed = prev_health != reading.health
    if not health_changed and not changes:
        print("No changes detected.")
        return 0

    health_line = "Health: {} -> {}".format(prev_health, reading.health) if health_changed else "Health: {} (no change)".format(reading.health)
    change_block = "Changed attributes:\n" + "\n".join(changes) if changes else "Changed attributes: none"
    title = "Disk {} changed for {}".format(reading.device_label, HOST_NAME)
    message = "\n".join([
        "Device: {}".format(reading.device_line),
        "Model: {}".format(reading.model),
        "Serial: {}".format(reading.serial),
        "Size: {}".format(reading.size),
        health_line,
        "",
        change_block,
    ])

    #Send the notification, and only then update the snapshot, so the change is reported again next run if sending fails:
    if not send_gotify(title, message, args.dry_run):
        print("Chaoscontrolmon: the change notification could not be sent to Gotify. The snapshot was not updated, so it will be sent again next run.")
        return 1
    state_file.write_text(current_text, encoding="utf-8")
    print("Changes detected. Notification {}.".format("printed (dry run)" if args.dry_run else "sent"))
    return 0


def main():
    ap = argparse.ArgumentParser(description="Disk health monitor with Gotify notifications.")
    ap.add_argument("device", nargs="?", default="", help="smartctl device such as /dev/sda, or a CrystalDiskInfo disk number")
    ap.add_argument("--cdi-disk", type=int, default=None, help="CrystalDiskInfo disk number to use if falling back (default 1)")
    ap.add_argument("--data-dir", default=str(DEFAULT_DATA_DIR))
    ap.add_argument("--smartctl", default="")
    ap.add_argument("--cdi-report", default="")
    ap.add_argument("--source", choices=["auto", "smartctl", "cdi"], default="auto")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--no-elevate", action="store_true", help="do not run again with admin or root rights")
    #Used internally when the script runs itself again with admin or root rights:
    ap.add_argument("--elevated-child", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--output-file", default="", help=argparse.SUPPRESS)
    args = ap.parse_args()

    #The elevated copy on Windows runs in a hidden window, so its output goes to a file the first copy prints:
    if args.output_file:
        sys.stdout = sys.stderr = open(args.output_file, "w", encoding="utf-8")

    #Any unexpected error is reported to Gotify too:
    device_name = DeviceName()
    try:
        return check_disk(args, device_name)
    except Exception as e:
        return send_failure(device_name, "Unexpected error: {}: {}".format(type(e).__name__, e), args.dry_run)


if __name__ == "__main__":
    sys.exit(main())
