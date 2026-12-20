#!/bin/bash
#=====================================================================
#Purpose: one key toggles the Paseo desktop app window on KDE Plasma 5 (X11), like a drop-down terminal
#         no Paseo window -> launch Paseo
#         Paseo focused   -> minimize it
#         otherwise       -> restore it and bring it to the front
#Usage:   bind it to a key: System Settings > Shortcuts > Add New > Command or Script
#         (remove any existing shortcut that launches Paseo directly, or each press opens another copy)
#Deps:    xprop (x11-utils), dbus-send (dbus), pgrep (procps) and KWin; nothing extra to install on a KDE desktop
#Notes:
#1. Make the script executable via chmod a+x
#2. Tested on Debian 12 with KDE Plasma 5.27 on X11; Plasma 6 changed KWin's script API, so it needs edits there
#3. Set the three variables below to match your install:
#     PASEO_CMD:   the Exec= line of Paseo's .desktop file (default install: /opt/Paseo/Paseo)
#     PASEO_BIN:   the process that owns the window (check with: xprop _NET_WM_PID, click the window, then ps -p <pid>)
#     PASEO_CLASS: the window class (check with: xprop WM_CLASS, then click the Paseo window)
#4. Minimizing and raising are done by a small one-off KWin script sent over D-Bus, so no xdotool or wmctrl is needed
#5. If Paseo is running with no window (for example hidden in the tray) it shows a popup instead of starting a second copy
#=====================================================================
PASEO_CMD=/opt/Paseo/Paseo          #launcher, from /usr/share/applications/Paseo.desktop
PASEO_BIN=/opt/Paseo/Paseo.bin      #process that owns the window
PASEO_CLASS='"paseo", "Paseo"'      #WM_CLASS exactly as xprop prints it
JS=${XDG_RUNTIME_DIR:-/tmp}/paseo-toggle.js
NAME=paseo-toggle
K="dbus-send --session --print-reply --dest=org.kde.KWin"
#=====================================================================
#Find Paseo's window among the windows KWin manages (minimized ones included)
WIN=""
for w in $(xprop -root _NET_CLIENT_LIST | grep -o '0x[0-9a-f]*'); do
  if xprop -id "$w" WM_CLASS 2>/dev/null | grep -qF "$PASEO_CLASS"; then WIN=$w; break; fi
done
#=====================================================================
#No window: launch Paseo, unless it is already running without a window (avoids a duplicate)
if [ -z "$WIN" ]; then
  if pgrep -f "^$PASEO_BIN" >/dev/null; then
    command -v kdialog >/dev/null && kdialog --passivepopup "Paseo is running but has no window" 5
    exit 1
  fi
  setsid "$PASEO_CMD" >/dev/null 2>&1 </dev/null &
  exit 0
fi
#=====================================================================
#Window exists: have KWin minimize it (if focused) or raise it, via a one-off KWin script
cat > "$JS" <<EOF
var c = workspace.clientList().filter(function (x) { return x.windowId == $WIN; })[0];
if (c) {
  if (workspace.activeClient == c && !c.minimized) { c.minimized = true; }
  else { c.minimized = false; workspace.activeClient = c; }
}
EOF
#Unload the previous press's script here, not right after run, in case KWin is still loading it
$K /Scripting org.kde.kwin.Scripting.unloadScript string:$NAME >/dev/null 2>&1
ID=$($K /Scripting org.kde.kwin.Scripting.loadScript string:"$JS" string:$NAME | awk '/int32/{print $2}')
[ -n "$ID" ] && [ "$ID" -ge 0 ] || exit 1
  #Plasma 5 exposes the loaded script at /<id>, Plasma 6 at /Scripting/Script<id>
$K /$ID org.kde.kwin.Script.run >/dev/null 2>&1 || $K /Scripting/Script$ID org.kde.kwin.Script.run >/dev/null
