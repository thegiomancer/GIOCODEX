#=================================================================================================================================================
#jiuweihui.ps1
#=================================================================================================================================================
#This PowerShell script takes a daily snapshot of every open Firefox tab and a backup of the Firefox bookmarks, so a bad session restore
#or lost bookmarks can be recovered from later.
#It never opens, closes, or writes to Firefox or its profile: it only reads the session file Firefox keeps on disk.
#Each run writes three dated files into <BackupRoot>\<YYYY>\<MM-MonthName>\ :
 #YYYY-MM-DD_HHmm_firefox-session.jsonlz4  (byte copy of Firefox's live session file, restorable into Firefox)
 #YYYY-MM-DD_HHmm_firefox-tabs.txt         (every window and tab: title, URL, last accessed, plus recently closed tabs)
 #YYYY-MM-DD_HHmm_firefox-tabs.html        (same list with clickable links)
#If Firefox is running and its history database is more than $StaleHours hours newer than its session file, a STALE warning is written
#to the top of the tab list and to debug.log and a Gotify notification is sent. This catches a Firefox that has stopped saving its session:
#browsing keeps landing in history, but tabs opened since the last session save would be lost on a crash or a bad restore.
#When you see it, restart Firefox so it writes a fresh session file.
#Plain file age is not used because Firefox does not rewrite the session file while nothing changes (idle PC).
#Each run also backs up the bookmarks into <BookmarkRoot>\<YYYY>\<MM-MonthName>\ :
 #YYYY-MM-DD_HHmm_firefox-bookmarks.html     (CURRENT bookmarks read from a copy of places.sqlite with Windows' built-in winsqlite3.dll;
                                             #standard bookmarks HTML: open it in a browser, or import it into Firefox / any browser)
 #YYYY-MM-DD_HHmm_firefox-bookmarks.jsonlz4  (byte copy of Firefox's newest automatic bookmark backup from the profile's bookmarkbackups
                                             #folder; Firefox makes those about once a day, so this one can be up to a day older than the HTML)
#The tab snapshot and the bookmark backup run independently: if one fails the other still runs.
#A failed part writes YYYY-MM-DD_HHmm_firefox-tabs-FAILED.log or YYYY-MM-DD_HHmm_firefox-bookmarks-FAILED.log (error, profile, files tried,
#PowerShell error details) into that part's own <YYYY>\<MM-MonthName>\ folder, also prints it to debug.log, sends a Gotify notification,
#and the run exits with code 1 (Last Run Result in Task Scheduler).
#Compatible with Windows 10 and Windows 11 (Windows PowerShell 5.1). No admin rights needed.
#jiuweihui.sh is the Linux version: same files, same folder layout, same notifications.
#It can be ran with optional arguments. For example: '.\jiuweihui.ps1 -StaleHours -1' (forces a stale warning, useful as a test).
#The script is designed to run as the Firefox user and be called via Task Scheduler.
#Example Task Scheduler settings:
 #General:
  #Run only when user is logged on (no admin needed to register; Firefox only runs while you are logged on anyway)
 #Trigger:
  #Daily at 12:00 PM, Settings: Run task as soon as possible after a scheduled start is missed
 #Action:
  #Start a program
 #Program/script:
  #conhost.exe   (--headless runs the console with no visible window, so nothing flashes at noon)
 #Arguments:
  #--headless cmd.exe /c C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Storage\Scripts\jiuweihui.ps1" > "C:\Storage\Backups\Firefox\Firefox Tab Backups\debug.log" 2>&1
 #Start in (optional):
  #C:\Storage\Scripts
#If running directly in Powershell, you may need to first run the following command to unrestrict:
 #Set-ExecutionPolicy Unrestricted -Scope CurrentUser
#How to restore from a snapshot:
 #Option 1: open the dated .html file and reopen the tabs you need from it.
 #Option 2 (full restore): close Firefox completely, copy the dated _firefox-session.jsonlz4 into the profile folder
  #(%APPDATA%\Mozilla\Firefox\Profiles\<profile>\) renamed to sessionstore.jsonlz4, then start Firefox.
  #Back up the existing sessionstore.jsonlz4 and sessionstore-backups folder first.
#How to restore bookmarks:
 #From the HTML (newest): Firefox > Bookmarks > Manage Bookmarks > Import and Backup > Import Bookmarks from HTML (adds them alongside existing ones).
 #From the .jsonlz4 (Firefox's native format, replaces ALL current bookmarks): Manage Bookmarks > Import and Backup > Restore > Choose File.
#=================================================================================================================================================

#=================================================================================================================================================
#Variables
#=================================================================================================================================================
#Optional overrides: the Firefox profile folder (auto-detected when empty) and the stale threshold in hours:
param(
    [string]$ProfileDir = "",
    [double]$StaleHours = 2
)

#This is the root directory which snapshots are placed in (a year\month folder tree is created under it):
$BackupRoot = "C:\Storage\Backups\Firefox\Firefox Tab Backups"

#This is the root directory which bookmark backups are placed in (same year\month folder tree; bookmark files are small and kept forever):
$BookmarkRoot = "C:\Storage\Backups\Firefox\Firefox Bookmarks Backups"

#Days to keep the .jsonlz4 session copies (the .txt and .html tab lists are kept forever). Set to 0 to keep everything:
$SessionRetentionDays = 90

#Gotify base URL:
$GotifyUrl = "notify.domain.com"
#Gotify token (Firefox backup app):
$GotifyToken = "H4HG0771M"

#=================================================================================================================================================
#Functions
#=================================================================================================================================================
#Send a Gotify notification (same call pattern as chaoscontrolmon; --form-string so message text is never read as a file):
#Every notification is tagged with this computer's hostname so the source is clear when several PCs report to the same Gotify app.
function Send-Gotify([string]$Title, [string]$Message) {
    $Title = "[$env:COMPUTERNAME] $Title"
    curl.exe -X POST -fs -o nul --retry 1 "https://${GotifyUrl}/message?token=${GotifyToken}" --form-string "title=$Title" --form-string "message=$Message" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Output "Gotify notification failed (curl exit $LASTEXITCODE)" }
}

#Read a file even while Firefox has it open (shared read, no lock taken on Firefox's side):
function Read-SharedBytes([string]$Path) {
    $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    try {
        $ms = New-Object System.IO.MemoryStream
        $fs.CopyTo($ms)
        return ,$ms.ToArray()
    } finally {
        $fs.Dispose()
    }
}

#Convert Firefox millisecond epoch values to local time text:
function Format-Ms($Ms) {
    if (-not $Ms) { return "-" }
    return ([DateTimeOffset]::FromUnixTimeMilliseconds([long][double]$Ms)).LocalDateTime.ToString("yyyy-MM-dd HH:mm")
}

#Firefox mozLz4 decoder (8-byte magic + 4-byte size + raw LZ4 block) and a JSON parser without the PS 5.1 ConvertFrom-Json size limits.
#Loaded inside the try block below so a compile failure is also caught and logged:
function Initialize-Decoder {
Add-Type -ErrorAction Stop -ReferencedAssemblies System.Web.Extensions -TypeDefinition @"
using System;
using System.Text;
using System.Web.Script.Serialization;
public static class FirefoxTabSnap {
    public static string DecodeMozLz4(byte[] d) {
        if (d.Length < 12 || Encoding.ASCII.GetString(d, 0, 8) != "mozLz40\0") throw new Exception("Not a mozLz4 file");
        int size = BitConverter.ToInt32(d, 8);
        byte[] o = new byte[size];
        int i = 12, op = 0, n = d.Length;
        while (i < n) {
            int t = d[i++];
            int lit = t >> 4;
            if (lit == 15) { int b; do { b = d[i++]; lit += b; } while (b == 255); }
            Buffer.BlockCopy(d, i, o, op, lit); i += lit; op += lit;
            if (i >= n) break;
            int off = d[i] | (d[i + 1] << 8); i += 2;
            int m = t & 15;
            if (m == 15) { int b; do { b = d[i++]; m += b; } while (b == 255); }
            m += 4;
            int s = op - off;
            for (int k = 0; k < m; k++) o[op++] = o[s + k];
        }
        return Encoding.UTF8.GetString(o, 0, op);
    }
    public static object ParseJson(string json) {
        JavaScriptSerializer js = new JavaScriptSerializer();
        js.MaxJsonLength = Int32.MaxValue;
        js.RecursionLimit = 1000;
        return js.DeserializeObject(json);
    }
}
"@
}

#Find the profile Firefox actually launches ([Install...] Default= in profiles.ini):
function Resolve-FirefoxProfile {
    $FirefoxRoot = Join-Path $env:APPDATA "Mozilla\Firefox"
    $InInstall = $false
    foreach ($Line in (Get-Content (Join-Path $FirefoxRoot "profiles.ini"))) {
        if ($Line -match '^\[(.+)\]$') { $InInstall = $Matches[1] -like 'Install*'; continue }
        if ($InInstall -and $Line -match '^Default=(.+)$') { return (Join-Path $FirefoxRoot ($Matches[1] -replace '/', '\')) }
    }
    throw "Could not find the default Firefox profile in profiles.ini"
}

#Write a dated failure log into a part's year\month folder and return its path (Part is "tabs" or "bookmarks"):
function Write-FailureLog([string]$Root, [string]$Part, $Err, [string[]]$Tried) {
    $FailDir = Join-Path $Root (Join-Path $Now.ToString("yyyy") $Now.ToString("MM-MMMM", $Inv))
    if (-not (Test-Path $FailDir)) {
        New-Item -ItemType Directory -Path $FailDir -Force | Out-Null
    }
    $FailFile = Join-Path $FailDir "${Stamp}_firefox-$Part-FAILED.log"
    $FailLines = @(
        "Firefox $Part backup FAILED"
        "Time: $($Now.ToString('yyyy-MM-dd HH:mm:ss'))"
        "Computer: $env:COMPUTERNAME   User: $env:USERNAME"
        "Profile: $ProfileDir"
        "Firefox running: $([bool](Get-Process firefox -ErrorAction SilentlyContinue))"
        "Error: $($Err.Exception.Message)"
        ""
        "Files tried:"
    )
    if ($Tried -and $Tried.Count) { $FailLines += ($Tried | ForEach-Object { "  $_" }) } else { $FailLines += "  (none reached)" }
    $FailLines += @("", "PowerShell error details:", ($Err | Out-String), "Script stack:", $Err.ScriptStackTrace)
    [System.IO.File]::WriteAllLines($FailFile, [string[]]$FailLines, (New-Object System.Text.UTF8Encoding($true)))
    return $FailFile
}

#Minimal reader for Windows' built-in SQLite (C:\Windows\System32\winsqlite3.dll), used to read bookmarks from a copy of places.sqlite:
function Initialize-Sqlite {
Add-Type -ErrorAction Stop -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class FirefoxTabSnapSqlite {
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi, CharSet = CharSet.Unicode)] static extern int sqlite3_open16(string f, out IntPtr db);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_close(IntPtr db);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi, CharSet = CharSet.Unicode)] static extern int sqlite3_prepare16_v2(IntPtr db, string sql, int n, out IntPtr st, IntPtr tail);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_step(IntPtr st);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_finalize(IntPtr st);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_column_count(IntPtr st);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi)] static extern int sqlite3_column_type(IntPtr st, int i);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi)] static extern long sqlite3_column_int64(IntPtr st, int i);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi)] static extern IntPtr sqlite3_column_text16(IntPtr st, int i);
    [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Winapi)] static extern IntPtr sqlite3_errmsg16(IntPtr db);
    public static List<object[]> Query(string file, string sql) {
        IntPtr db; IntPtr st;
        if (sqlite3_open16(file, out db) != 0) { string m = Marshal.PtrToStringUni(sqlite3_errmsg16(db)); sqlite3_close(db); throw new Exception("SQLite open failed: " + m); }
        try {
            if (sqlite3_prepare16_v2(db, sql, -1, out st, IntPtr.Zero) != 0) throw new Exception("SQLite prepare failed: " + Marshal.PtrToStringUni(sqlite3_errmsg16(db)));
            var rows = new List<object[]>();
            try {
                int rc;
                while ((rc = sqlite3_step(st)) == 100) {
                    int n = sqlite3_column_count(st); var r = new object[n];
                    for (int i = 0; i < n; i++) {
                        int t = sqlite3_column_type(st, i);
                        if (t == 5) r[i] = null; else if (t == 1) r[i] = sqlite3_column_int64(st, i); else r[i] = Marshal.PtrToStringUni(sqlite3_column_text16(st, i));
                    }
                    rows.Add(r);
                }
                if (rc != 101) throw new Exception("SQLite step failed: " + Marshal.PtrToStringUni(sqlite3_errmsg16(db)));
            } finally { sqlite3_finalize(st); }
            return rows;
        } finally { sqlite3_close(db); }
    }
}
"@
}

#Build a standard bookmarks HTML file (the Netscape format Firefox itself exports) from places.sqlite rows:
function ConvertTo-BookmarksHtml($Rows) {
    #Rows arrive sorted by parent then position, so each folder's list is already in display order.
    #Row columns: 0 id, 1 parent, 2 type (1 bookmark, 2 folder, 3 separator), 3 position, 4 title, 5 url, 6 dateAdded, 7 lastModified, 8 fk, 9 keyword, 10 guid
    $Children = @{}; $ById = @{}
    foreach ($R in $Rows) {
        $ById[[long]$R[0]] = $R
        $P = [long]$R[1]
        if (-not $Children.ContainsKey($P)) { $Children[$P] = New-Object System.Collections.ArrayList }
        [void]$Children[$P].Add($R)
    }
    $Roots = @{}
    foreach ($R in $Rows) { if ($R[10] -in 'menu________','toolbar_____','tags________','unfiled_____','mobile______') { $Roots[[string]$R[10]] = [long]$R[0] } }

    #Tags live as folders under the tags root; map each place (fk) to its tag names:
    $TagsOf = @{}
    if ($Roots.ContainsKey('tags________') -and $Children.ContainsKey($Roots['tags________'])) {
        foreach ($TagFolder in $Children[$Roots['tags________']]) {
            if ($Children.ContainsKey([long]$TagFolder[0])) {
                foreach ($T in $Children[[long]$TagFolder[0]]) {
                    if ($null -ne $T[8]) { $K = [long]$T[8]; if (-not $TagsOf.ContainsKey($K)) { $TagsOf[$K] = @() }; $TagsOf[$K] += [string]$TagFolder[4] }
                }
            }
        }
    }

    $Out = New-Object System.Collections.Generic.List[string]
    $Enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
    $Sec = { param($us) if ($null -eq $us) { "0" } else { [string][long]([long]$us / 1000000) } }

    $WriteFolder = $null
    $WriteFolder = {
        param([long]$FolderId, [string]$Indent)
        if (-not $Children.ContainsKey($FolderId)) { return }
        foreach ($R in $Children[$FolderId]) {
            switch ([long]$R[2]) {
                1 {
                    $Attr = "HREF=""$(& $Enc $R[5])"" ADD_DATE=""$(& $Sec $R[6])"" LAST_MODIFIED=""$(& $Sec $R[7])"""
                    if ($R[9]) { $Attr += " SHORTCUTURL=""$(& $Enc $R[9])""" }
                    if ($null -ne $R[8] -and $TagsOf.ContainsKey([long]$R[8])) { $Attr += " TAGS=""$(& $Enc ($TagsOf[[long]$R[8]] -join ','))""" }
                    $Out.Add("$Indent<DT><A $Attr>$(& $Enc $R[4])</A>")
                }
                2 {
                    $Out.Add("$Indent<DT><H3 ADD_DATE=""$(& $Sec $R[6])"" LAST_MODIFIED=""$(& $Sec $R[7])"">$(& $Enc $R[4])</H3>")
                    $Out.Add("$Indent<DL><p>")
                    & $WriteFolder ([long]$R[0]) ($Indent + "    ")
                    $Out.Add("$Indent</DL><p>")
                }
                3 { $Out.Add("$Indent<HR>") }
            }
        }
    }

    $Out.Add("<!DOCTYPE NETSCAPE-Bookmark-file-1>")
    $Out.Add("<!-- Firefox bookmarks backup made by jiuweihui.ps1 on $($Now.ToString('yyyy-MM-dd HH:mm')) from $env:COMPUTERNAME -->")
    $Out.Add("<META HTTP-EQUIV=""Content-Type"" CONTENT=""text/html; charset=UTF-8"">")
    $Out.Add("<TITLE>Bookmarks</TITLE>")
    $Out.Add("<H1>Bookmarks Menu</H1>")
    $Out.Add("")
    $Out.Add("<DL><p>")
    if ($Roots.ContainsKey('menu________')) { & $WriteFolder $Roots['menu________'] "    " }
    $Special = @(
        @('toolbar_____', 'Bookmarks Toolbar', 'PERSONAL_TOOLBAR_FOLDER'),
        @('unfiled_____', 'Other Bookmarks', 'UNFILED_BOOKMARKS_FOLDER'),
        @('mobile______', 'Mobile Bookmarks', 'MOBILE_BOOKMARKS_FOLDER')
    )
    foreach ($S in $Special) {
        if (-not $Roots.ContainsKey($S[0])) { continue }
        $Id = $Roots[$S[0]]
        if ($S[0] -ne 'toolbar_____' -and -not $Children.ContainsKey($Id)) { continue }
        $R = $ById[$Id]
        $Out.Add("    <DT><H3 ADD_DATE=""$(& $Sec $R[6])"" LAST_MODIFIED=""$(& $Sec $R[7])"" $($S[2])=""true"">$($S[1])</H3>")
        $Out.Add("    <DL><p>")
        & $WriteFolder $Id "        "
        $Out.Add("    </DL><p>")
    }
    $Out.Add("</DL>")
    return ,$Out
}

#=================================================================================================================================================
#Snapshot
#=================================================================================================================================================
$Now = Get-Date
$Stamp = $Now.ToString("yyyy-MM-dd_HHmm")
$Inv = [System.Globalization.CultureInfo]::InvariantCulture

$Errors = @()
$RunFailed = $false

try {
    #Make every error in the snapshot fatal so it reaches the failure log below:
    $ErrorActionPreference = 'Stop'
    Initialize-Decoder

    #Resolve the Firefox profile from profiles.ini ([Install...] Default= is the profile Firefox actually launches):
    if (-not $ProfileDir) { $ProfileDir = Resolve-FirefoxProfile }

    #Pick the freshest session file. While Firefox runs it keeps sessionstore-backups\recovery.jsonlz4 current (every ~15 s);
    #after a clean exit the session lives in sessionstore.jsonlz4 instead:
    $FirefoxRunning = [bool](Get-Process firefox -ErrorAction SilentlyContinue)
    $Candidates = @(
        (Join-Path $ProfileDir "sessionstore-backups\recovery.jsonlz4"),
        (Join-Path $ProfileDir "sessionstore-backups\recovery.baklz4")
    )
    $CleanExitFile = Join-Path $ProfileDir "sessionstore.jsonlz4"
    if (-not $FirefoxRunning -and (Test-Path $CleanExitFile)) {
        if (-not (Test-Path $Candidates[0]) -or (Get-Item $CleanExitFile).LastWriteTime -gt (Get-Item $Candidates[0]).LastWriteTime) {
            $Candidates = @($CleanExitFile) + $Candidates
        }
    }

    #Read and decode the first candidate that works (retry once per file in case Firefox is mid-rename):
    $Bytes = $null; $Session = $null; $SourceFile = $null
    foreach ($Candidate in $Candidates) {
        if (-not (Test-Path $Candidate)) { $Errors += "$Candidate : not found"; continue }
        for ($Try = 1; $Try -le 2 -and -not $Session; $Try++) {
            try {
                $Bytes = Read-SharedBytes $Candidate
                $Session = [FirefoxTabSnap]::ParseJson([FirefoxTabSnap]::DecodeMozLz4($Bytes))
                $SourceFile = $Candidate
            } catch {
                $Errors += "$Candidate : $($_.Exception.Message)"
                Start-Sleep -Seconds 2
            }
        }
        if ($Session) { break }
    }
    if (-not $Session) { throw ("No readable Firefox session file. " + ($Errors -join " | ")) }

    #Create the year\month folder, for example ...\2026\12-December:
    $MonthDir = Join-Path $BackupRoot (Join-Path $Now.ToString("yyyy") $Now.ToString("MM-MMMM", $Inv))
    if (-not (Test-Path $MonthDir)) {
        New-Item -ItemType Directory -Path $MonthDir -Force | Out-Null
    }
    $SessionCopy = Join-Path $MonthDir "${Stamp}_firefox-session.jsonlz4"
    $TxtFile = Join-Path $MonthDir "${Stamp}_firefox-tabs.txt"
    $HtmlFile = Join-Path $MonthDir "${Stamp}_firefox-tabs.html"

    #Save the exact bytes that were decoded, so the copy always matches the tab list:
    [System.IO.File]::WriteAllBytes($SessionCopy, $Bytes)

    #=============================================================================================================================================
    #Tab list
    #=============================================================================================================================================
    $Windows = @($Session["windows"])
    $TabCount = 0
    foreach ($W in $Windows) { $TabCount += @($W["tabs"]).Count }
    $LastUpdate = $null
    if ($Session.ContainsKey("session") -and $Session["session"].ContainsKey("lastUpdate")) { $LastUpdate = [double]$Session["session"]["lastUpdate"] }
    #Stale test: Firefox only rewrites the session file when tab state changes, so plain file age gives false alarms when the PC is idle.
    #Instead compare it with the history database: if history (places.sqlite / -wal) was written well AFTER the session's last update,
    #browsing happened that the session file did not capture.
    $AgeHours = $null
    if ($LastUpdate) {
        $LastUpdateTime = ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$LastUpdate)).LocalDateTime
        $PlacesTimes = @(Get-ChildItem -Path (Join-Path $ProfileDir "places.sqlite*") -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^places\.sqlite(-wal)?$' } | ForEach-Object { $_.LastWriteTime })
        if ($PlacesTimes.Count) { $AgeHours = (($PlacesTimes | Measure-Object -Maximum).Maximum - $LastUpdateTime).TotalHours }
    }
    $IsStale = $FirefoxRunning -and $AgeHours -ne $null -and $AgeHours -gt $StaleHours

    $Txt = New-Object System.Collections.Generic.List[string]
    $Html = New-Object System.Collections.Generic.List[string]
    $Enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }

    $Txt.Add("Firefox tab snapshot $($Now.ToString('yyyy-MM-dd HH:mm'))")
    $Txt.Add("Profile: $ProfileDir")
    $Txt.Add("Source: $SourceFile")
    $Txt.Add("Session last updated: $(Format-Ms $LastUpdate)   Firefox running: $FirefoxRunning")
    $Txt.Add("Windows: $($Windows.Count)   Tabs: $TabCount")
    if ($IsStale) { $Txt.Add("WARNING: Firefox history is {0:N1} hours newer than the session file. Tabs opened since the session update are NOT in this snapshot." -f $AgeHours) }
    $Txt.Add("")

    $Html.Add("<!DOCTYPE html><html><head><meta charset=""utf-8""><title>Firefox tabs $Stamp</title>")
    $Html.Add("<style>body{font-family:Segoe UI,Arial,sans-serif;margin:24px}h2{border-bottom:1px solid #ccc;margin-top:28px}td{padding:1px 8px;vertical-align:top}td.d{color:#666;white-space:nowrap}a{text-decoration:none}.warn{color:#b00;font-weight:bold}</style></head><body>")
    $Html.Add("<h1>Firefox tab snapshot $($Now.ToString('yyyy-MM-dd HH:mm'))</h1>")
    $Html.Add("<p>Session last updated $(Format-Ms $LastUpdate). $($Windows.Count) windows, $TabCount tabs.</p>")
    if ($IsStale) { $Html.Add("<p class=""warn"">Firefox history is {0:N1} hours newer than the session file. Tabs opened since the session update are not in this snapshot.</p>" -f $AgeHours) }

    $WinNum = 0
    foreach ($W in $Windows) {
        $WinNum++
        $Tabs = @($W["tabs"])
        #Tab group names, when the window uses tab groups:
        $GroupNames = @{}
        if ($W.ContainsKey("groups")) { foreach ($G in @($W["groups"])) { if ($G -and $G.ContainsKey("id")) { $GroupNames[[string]$G["id"]] = [string]$G["name"] } } }
        $Txt.Add(("=" * 100))
        $Txt.Add("Window $WinNum ($($Tabs.Count) tabs)")
        $Txt.Add(("=" * 100))
        $Html.Add("<h2>Window $WinNum ($($Tabs.Count) tabs)</h2><table>")
        $TabNum = 0
        foreach ($T in $Tabs) {
            $TabNum++
            $Entries = @($T["entries"])
            $Url = ""; $Title = ""
            if ($Entries.Count -gt 0) {
                $Idx = 1
                if ($T.ContainsKey("index")) { $Idx = [int]$T["index"] }
                if ($Idx -lt 1 -or $Idx -gt $Entries.Count) { $Idx = $Entries.Count }
                $E = $Entries[$Idx - 1]
                $Url = [string]$E["url"]; $Title = [string]$E["title"]
            }
            if (-not $Title) { $Title = $Url }
            $Marks = @()
            if ($T.ContainsKey("pinned") -and $T["pinned"]) { $Marks += "pinned" }
            if ($T.ContainsKey("groupId") -and $T["groupId"]) {
                $Gid = [string]$T["groupId"]
                if ($GroupNames.ContainsKey($Gid) -and $GroupNames[$Gid]) { $Marks += "group: $($GroupNames[$Gid])" } else { $Marks += "group" }
            }
            $MarkText = ""
            if ($Marks.Count) { $MarkText = " [" + ($Marks -join ", ") + "]" }
            $Accessed = Format-Ms $T["lastAccessed"]
            $Txt.Add(("{0,4}. {1}{2}" -f $TabNum, $Title, $MarkText))
            $Txt.Add("      $Url")
            $Txt.Add("      last accessed $Accessed")
            $Html.Add("<tr><td class=""d"">$TabNum</td><td class=""d"">$Accessed</td><td><a href=""$(& $Enc $Url)"" target=""_blank"">$(& $Enc $Title)</a>$(& $Enc $MarkText)</td></tr>")
        }
        $Html.Add("</table>")

        #Recently closed tabs in this window:
        $Closed = @()
        if ($W.ContainsKey("_closedTabs")) { $Closed = @($W["_closedTabs"]) }
        if ($Closed.Count) {
            $Txt.Add("")
            $Txt.Add("  Recently closed tabs in window ${WinNum}:")
            $Html.Add("<h3>Recently closed tabs in window $WinNum</h3><table>")
            foreach ($C in $Closed) {
                $CEntries = @()
                if ($C.ContainsKey("state") -and $C["state"].ContainsKey("entries")) { $CEntries = @($C["state"]["entries"]) }
                if ($CEntries.Count -eq 0) { continue }
                $CE = $CEntries[$CEntries.Count - 1]
                $CTitle = [string]$CE["title"]; if (-not $CTitle) { $CTitle = [string]$CE["url"] }
                $Txt.Add("    closed $(Format-Ms $C['closedAt'])  $CTitle")
                $Txt.Add("      $($CE['url'])")
                $Html.Add("<tr><td class=""d"">closed $(Format-Ms $C['closedAt'])</td><td><a href=""$(& $Enc $CE['url'])"" target=""_blank"">$(& $Enc $CTitle)</a></td></tr>")
            }
            $Html.Add("</table>")
        }
        $Txt.Add("")
    }

    #Recently closed windows:
    $ClosedWindows = @()
    if ($Session.ContainsKey("_closedWindows")) { $ClosedWindows = @($Session["_closedWindows"]) }
    if ($ClosedWindows.Count) {
        $Txt.Add(("=" * 100))
        $Txt.Add("Recently closed windows")
        $Txt.Add(("=" * 100))
        $Html.Add("<h2>Recently closed windows</h2><table>")
        foreach ($CW in $ClosedWindows) {
            foreach ($T in @($CW["tabs"])) {
                $Entries = @($T["entries"])
                if ($Entries.Count -eq 0) { continue }
                $E = $Entries[$Entries.Count - 1]
                $Title = [string]$E["title"]; if (-not $Title) { $Title = [string]$E["url"] }
                $Txt.Add("    closed $(Format-Ms $CW['closedAt'])  $Title")
                $Txt.Add("      $($E['url'])")
                $Html.Add("<tr><td class=""d"">closed $(Format-Ms $CW['closedAt'])</td><td><a href=""$(& $Enc $E['url'])"" target=""_blank"">$(& $Enc $Title)</a></td></tr>")
            }
        }
        $Html.Add("</table>")
    }
    $Html.Add("</body></html>")

    [System.IO.File]::WriteAllLines($TxtFile, $Txt, (New-Object System.Text.UTF8Encoding($true)))
    [System.IO.File]::WriteAllLines($HtmlFile, $Html, (New-Object System.Text.UTF8Encoding($false)))
    Write-Output "$($Now.ToString('yyyy-MM-dd HH:mm:ss')) Snapshot OK: $($Windows.Count) windows, $TabCount tabs, session updated $(Format-Ms $LastUpdate), source $SourceFile -> $MonthDir"

    #=============================================================================================================================================
    #Stale session warning and alert
    #=============================================================================================================================================
    if ($IsStale) {
        $Msg = "Firefox is running and its history is {0:N1} hours newer than its session file (session last updated $(Format-Ms $LastUpdate)). Tabs opened since then would be lost on a crash or bad restore. Restart Firefox soon. Snapshot saved to $TxtFile" -f $AgeHours
        Write-Output "STALE: $Msg"
        Send-Gotify "Jiuweihui: Firefox session file is stale" $Msg
    }

    #=============================================================================================================================================
    #Retention
    #=============================================================================================================================================
    #Remove .jsonlz4 session copies older than the retention window (tab lists are kept):
    if ($SessionRetentionDays -gt 0) {
        $Cutoff = $Now.AddDays(-$SessionRetentionDays)
        Get-ChildItem -Path $BackupRoot -Recurse -Filter "*_firefox-session.jsonlz4" -File -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt $Cutoff } |
            ForEach-Object { Write-Output "Pruning $($_.FullName)"; Remove-Item -LiteralPath $_.FullName -Force }
    }
} catch {
    #=============================================================================================================================================
    #Tab snapshot failure log
    #=============================================================================================================================================
    $Err = $_
    $RunFailed = $true
    $ErrorActionPreference = 'Continue'
    $Msg = "Tab snapshot failed at $($Now.ToString('yyyy-MM-dd HH:mm')): $($Err.Exception.Message)"
    Write-Output "FAILED: $Msg"
    try {
        $FailFile = Write-FailureLog $BackupRoot "tabs" $Err $Errors
        Write-Output "Failure log written to $FailFile"
        $Msg += " Details: $FailFile"
    } catch {
        Write-Output "Could not write the failure log: $($_.Exception.Message)"
    }
    Send-Gotify "Jiuweihui: tab snapshot FAILED" $Msg
}

#=================================================================================================================================================
#Bookmark backup
#=================================================================================================================================================
$BmTried = @()
try {
    $ErrorActionPreference = 'Stop'
    if (-not $ProfileDir) { $ProfileDir = Resolve-FirefoxProfile }

    $BmMonthDir = Join-Path $BookmarkRoot (Join-Path $Now.ToString("yyyy") $Now.ToString("MM-MMMM", $Inv))
    if (-not (Test-Path $BmMonthDir)) {
        New-Item -ItemType Directory -Path $BmMonthDir -Force | Out-Null
    }
    $BmHtmlFile = Join-Path $BmMonthDir "${Stamp}_firefox-bookmarks.html"
    $BmNativeFile = Join-Path $BmMonthDir "${Stamp}_firefox-bookmarks.jsonlz4"

    #1) Current bookmarks: copy places.sqlite (+ its -wal journal, which holds the newest changes) into a private work folder with
    #shared read, so Firefox is never locked, then read the copy. Retry in case Firefox was mid-write while the copy was taken:
    Initialize-Sqlite
    $WorkDir = Join-Path $BookmarkRoot "_work"
    $Rows = $null
    for ($Try = 1; $Try -le 3 -and -not $Rows; $Try++) {
        try {
            if (Test-Path $WorkDir) { Remove-Item -LiteralPath $WorkDir -Recurse -Force }
            New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
            foreach ($Name in 'places.sqlite', 'places.sqlite-wal') {
                $Src = Join-Path $ProfileDir $Name
                if (Test-Path $Src) { [System.IO.File]::WriteAllBytes((Join-Path $WorkDir $Name), (Read-SharedBytes $Src)) }
                elseif ($Name -eq 'places.sqlite') { throw "$Src not found" }
            }
            $Rows = [FirefoxTabSnapSqlite]::Query((Join-Path $WorkDir 'places.sqlite'),
                "SELECT b.id, b.parent, b.type, b.position, b.title, p.url, b.dateAdded, b.lastModified, b.fk, k.keyword, b.guid " +
                "FROM moz_bookmarks b LEFT JOIN moz_places p ON p.id = b.fk LEFT JOIN moz_keywords k ON k.place_id = b.fk ORDER BY b.parent, b.position")
        } catch {
            $BmTried += "places.sqlite (attempt $Try): $($_.Exception.Message)"
            Start-Sleep -Seconds 2
        }
    }
    if (Test-Path $WorkDir) { Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
    if (-not $Rows -or $Rows.Count -eq 0) { throw ("Could not read bookmarks from places.sqlite. " + ($BmTried -join " | ")) }

    $BmHtml = ConvertTo-BookmarksHtml $Rows
    [System.IO.File]::WriteAllLines($BmHtmlFile, $BmHtml, (New-Object System.Text.UTF8Encoding($false)))
    $BmCount = @($Rows | Where-Object { [long]$_[2] -eq 1 }).Count
    $BmFolders = @($Rows | Where-Object { [long]$_[2] -eq 2 }).Count

    #2) Firefox's own newest automatic bookmark backup (native restore format), copied byte for byte:
    $Native = Get-ChildItem -Path (Join-Path $ProfileDir "bookmarkbackups") -Filter "bookmarks-*.jsonlz4" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $NativeText = "no automatic Firefox bookmark backup found"
    if ($Native) {
        [System.IO.File]::WriteAllBytes($BmNativeFile, (Read-SharedBytes $Native.FullName))
        $NativeText = "native copy of $($Native.Name) (made $($Native.LastWriteTime.ToString('yyyy-MM-dd HH:mm')))"
    }
    Write-Output "$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) Bookmarks OK: $BmCount bookmarks in $BmFolders folders -> $BmHtmlFile; $NativeText"
} catch {
    #=============================================================================================================================================
    #Bookmark backup failure log
    #=============================================================================================================================================
    $Err = $_
    $RunFailed = $true
    $ErrorActionPreference = 'Continue'
    $Msg = "Bookmark backup failed at $($Now.ToString('yyyy-MM-dd HH:mm')): $($Err.Exception.Message)"
    Write-Output "FAILED: $Msg"
    try {
        $FailFile = Write-FailureLog $BookmarkRoot "bookmarks" $Err $BmTried
        Write-Output "Failure log written to $FailFile"
        $Msg += " Details: $FailFile"
    } catch {
        Write-Output "Could not write the failure log: $($_.Exception.Message)"
    }
    Send-Gotify "Jiuweihui: bookmark backup FAILED" $Msg
}

if ($RunFailed) { exit 1 } else { exit 0 }
