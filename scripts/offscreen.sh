#!/usr/bin/env bash
# Off-screen Wayland runner for cub using kwin_wayland --virtual.
# Isolates XDG_RUNTIME_DIR, HOME, XDG_CONFIG_HOME, Wayland socket and D-Bus session
# under a temporary directory, unsets DISPLAY so the user's desktop is never touched,
# captures PNG screenshots via KWin ScreenShot2, and cleans up on exit.
#
# Usage:
#   scripts/offscreen.sh [options] [-- cub-args...]
#
# Options:
#   --cub PATH         Path to cub binary (default: ./build/cub)
#   --width N          Virtual output width in pixels (default: 1000)
#   --height N         Virtual output height in pixels (default: 640)
#   --out PATH         Output PNG path for default screenshot (default: /tmp/cub-offscreen.png)
#   --init PATH        Optional init.lua copied into the isolated HOME/.config/cub/init.lua
#   --driver CMD       Optional command run inside the virtual D-Bus/Wayland session with
#                      CUB_PID, OFFSCREEN_SHOT, OFFSCREEN_DIR, WAYLAND_DISPLAY exported
#   --wait SECS        Seconds to wait before taking the default screenshot (default: 1.5)
#   --timeout SECS     Hard timeout for the whole session (default: 45)
#   -h, --help         Show this help
set -euo pipefail

CUB_BIN="./build/cub"
WIDTH=1000
HEIGHT=640
OUT_PNG="/tmp/cub-offscreen.png"
INIT_LUA=""
DRIVER_CMD=""
WAIT_SECS="1.5"
TIMEOUT_SECS=45
CUB_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cub)     CUB_BIN="$2"; shift 2 ;;
    --width)   WIDTH="$2"; shift 2 ;;
    --height)  HEIGHT="$2"; shift 2 ;;
    --out)     OUT_PNG="$2"; shift 2 ;;
    --init)    INIT_LUA="$2"; shift 2 ;;
    --driver)  DRIVER_CMD="$2"; shift 2 ;;
    --wait)    WAIT_SECS="$2"; shift 2 ;;
    --timeout) TIMEOUT_SECS="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    --) shift; CUB_ARGS+=("$@"); break ;;
    *)  CUB_ARGS+=("$1"); shift ;;
  esac
done

if [[ ! -x "$CUB_BIN" ]]; then
  echo "offscreen.sh: cub binary not executable: $CUB_BIN" >&2
  exit 1
fi
CUB_BIN="$(realpath "$CUB_BIN")"

WORK_DIR="$(mktemp -d /tmp/cub-offscreen.XXXXXX)"
SOCK_NAME="cub-offscreen-$$"
mkdir -p "$WORK_DIR/run" "$WORK_DIR/cfg" "$WORK_DIR/home/.config/cub"
chmod 700 "$WORK_DIR/run"

if [[ -n "$INIT_LUA" ]]; then
  cp "$INIT_LUA" "$WORK_DIR/home/.config/cub/init.lua"
fi

cat >"$WORK_DIR/shot.py" <<'PYEOF'
import dbus, os, sys, threading
from PIL import Image

bus = dbus.SessionBus()
o = dbus.Interface(
    bus.get_object("org.kde.KWin.ScreenShot2", "/org/kde/KWin/ScreenShot2"),
    "org.kde.KWin.ScreenShot2",
)
r, w = os.pipe()
data = bytearray()
def rd():
    while True:
        b = os.read(r, 1 << 16)
        if not b:
            break
        data.extend(b)
t = threading.Thread(target=rd)
t.start()
m = o.CaptureWorkspace({}, dbus.types.UnixFd(w))
os.close(w)
t.join()
os.close(r)
W, H, S = int(m["width"]), int(m["height"]), int(m["stride"])
Image.frombuffer("RGBA", (W, H), bytes(data), "raw", "BGRA", S, 1).convert("RGB").save(sys.argv[1])
PYEOF

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

export WORK_DIR SOCK_NAME CUB_BIN WIDTH HEIGHT OUT_PNG DRIVER_CMD WAIT_SECS

timeout "$TIMEOUT_SECS" env -u DISPLAY \
  XDG_RUNTIME_DIR="$WORK_DIR/run" \
  XDG_CONFIG_HOME="$WORK_DIR/cfg" \
  KWIN_SCREENSHOT_NO_PERMISSION_CHECKS=1 \
  dbus-run-session bash -c '
    set -euo pipefail
    K="" C=""
    stop_procs() {
      [[ -n "$C" ]] && kill "$C" 2>/dev/null || true
      [[ -n "$K" ]] && kill "$K" 2>/dev/null || true
      wait 2>/dev/null || true
    }
    trap stop_procs EXIT

    kwin_wayland --virtual --width "$WIDTH" --height "$HEIGHT" \
      --no-lockscreen --socket "$SOCK_NAME" >"$WORK_DIR/kwin.log" 2>&1 &
    K=$!

    for _ in $(seq 1 40); do
      [[ -S "$WORK_DIR/run/$SOCK_NAME" ]] && break
      sleep 0.1
    done
    sleep 0.4

    HOME="$WORK_DIR/home" WAYLAND_DISPLAY="$SOCK_NAME" \
      "$CUB_BIN" "$@" >"$WORK_DIR/cub.log" 2>&1 &
    C=$!

    export CUB_PID="$C"
    export OFFSCREEN_DIR="$WORK_DIR"
    export OFFSCREEN_SHOT="python3 $WORK_DIR/shot.py"
    export WAYLAND_DISPLAY="$SOCK_NAME"

    if [[ -n "$DRIVER_CMD" ]]; then
      sleep 0.8
      eval "$DRIVER_CMD"
    else
      sleep "$WAIT_SECS"
      python3 "$WORK_DIR/shot.py" "$OUT_PNG"
    fi
  ' -- "${CUB_ARGS[@]}"
