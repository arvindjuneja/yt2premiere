#!/bin/bash
# Launch YouTube Downloader
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/venv/bin/activate"

# Pythons installed by uv ship their own Tcl/Tk but can't find it from a venv.
# Point them at it; other Pythons have no such folder or it is the right one.
if [ -z "$TCL_LIBRARY" ] && [ -z "$TK_LIBRARY" ]; then
    { read -r tcl; read -r tk; } < <(python3 -c '
import sys, tkinter
print(f"{sys.base_prefix}/lib/tcl{tkinter.TclVersion}")
print(f"{sys.base_prefix}/lib/tk{tkinter.TkVersion}")' 2>/dev/null)
    if [ -f "$tcl/init.tcl" ] && [ -f "$tk/tk.tcl" ]; then
        export TCL_LIBRARY="$tcl" TK_LIBRARY="$tk"
    fi
fi

python3 "$DIR/app.py"
