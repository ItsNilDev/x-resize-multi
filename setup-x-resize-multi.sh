#!/usr/bin/env bash
# x-resize-multi -- multi-monitor auto-resize + pointer fix for SPICE guests running XFCE (X11).
# Independent rewrite inspired by https://github.com/h0ek/x-resize (single-screen). See README for credits.
#   ./setup-x-resize-multi.sh              install (no evdev changes)
#   ./setup-x-resize-multi.sh --evdev      install + force tablets onto evdev with whole-screen calibration
#   ./setup-x-resize-multi.sh uninstall    remove everything this installer created
# Run as your NORMAL user (it uses sudo only for apt and /etc/X11).
set -euo pipefail

NAME=x-resize-multi
BIN="$HOME/.local/bin/$NAME"
UNIT_DIR="$HOME/.config/systemd/user"
UNIT="$UNIT_DIR/$NAME.service"
CONF_DIR="${XORG_CONF_DIR:-/etc/X11/xorg.conf.d}"
CONF="$CONF_DIR/70-tablet-evdev.conf"
MARK="# created by $NAME"

[ "$(id -u)" -eq 0 ] && { echo "Run as your normal user, not root."; exit 1; }

disable_old() {
  # Old variants: user or system services named x-resize / x-resize-xfce / mate-x-autoresize
  for s in x-resize.service x-resize-xfce.service mate-x-autoresize.service; do
    systemctl --user disable --now "$s" 2>/dev/null || true
    sudo systemctl disable --now "$s" 2>/dev/null || true
  done
}

if [ "${1:-}" = "uninstall" ]; then
  systemctl --user disable --now "$NAME.service" 2>/dev/null || true
  rm -f "$UNIT" "$BIN"
  systemctl --user daemon-reload || true
  if [ -f "$CONF" ] && grep -q "$MARK" "$CONF"; then sudo rm -f "$CONF"; echo "Removed $CONF (log out/in to apply)"; fi
  echo "Uninstalled $NAME."
  exit 0
fi

USE_EVDEV=0
[ "${1:-}" = "--evdev" ] && USE_EVDEV=1

# 1) packages
pkgs=(x11-xserver-utils x11-utils xinput)
[ "$USE_EVDEV" -eq 1 ] && pkgs+=(xserver-xorg-input-evdev)
missing=()
for p in "${pkgs[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p"); done
if [ "${#missing[@]}" -gt 0 ]; then sudo apt-get install -y "${missing[@]}"; fi

# 2) stop anything left over from the old x-resize variants
disable_old

# 3) the worker script
mkdir -p "$HOME/.local/bin" "$UNIT_DIR"
cat > "$BIN" <<'EOF'
#!/usr/bin/env bash
# x-resize-multi: apply the client-requested mode to ALL connected outputs, line them up
# left-to-right (Virtual-1, Virtual-2, ...), and calibrate absolute tablets (if evdev) to the whole X screen.
export DISPLAY="${DISPLAY:-:0}"
export XAUTHORITY="${XAUTHORITY:-$HOME/.Xauthority}"

log() { echo "[x-resize-multi] $*"; }

[ "${XDG_SESSION_TYPE:-x11}" = "wayland" ] && { log "Wayland session, exiting"; exit 0; }

# Print: <output> <preferred-mode|OFF|-> <current-geometry|->
read_outputs() {
  xrandr --query | awk '
    function flush() {
      if (name != "") print name, (pref == "" ? "-" : pref), (geom == "" ? "-" : geom)
      name = ""
    }
    /^Screen/ { next }
    /^[^ \t]/ {
      flush()
      g = ""
      if (match($0, /[0-9]+x[0-9]+\+[0-9]+\+[0-9]+/)) g = substr($0, RSTART, RLENGTH)
      if ($2 == "connected") { name = $1; pref = ""; geom = g }
      else if ($2 == "disconnected" && g != "") { print $1, "OFF", g }
      next
    }
    /^[ \t]+[0-9]+x[0-9]+/ {
      if (name != "" && pref == "" && $0 ~ /\+/) pref = $1
    }
    END { flush() }'
}

# After the layout changes, make the session agent re-report the (new, combined) screen size,
# otherwise spice-vdagentd may keep mapping the mouse onto a stale, smaller area.
restart_agent() {
  local now; now=$(date +%s)
  [ $((now - ${last_restart:-0})) -lt 3 ] && return 0
  last_restart=$now
  sleep 1
  log "restarting spice-vdagent so it re-reports the screen size"
  pkill -x spice-vdagent 2>/dev/null || true
  sleep 0.5
  if ! systemctl --user restart spice-vdagent.service 2>/dev/null; then
    setsid spice-vdagent >/dev/null 2>&1 &
  fi
}

reconcile() {
  local name pref geom w x=0 changed=0 first=1
  local args=()
  while read -r name pref geom; do
    if [ "$pref" = "OFF" ]; then
      args+=(--output "$name" --off); changed=1; continue
    fi
    [ "$pref" = "-" ] && continue
    w=${pref%%x*}
    [ "$geom" != "${pref}+${x}+0" ] && changed=1
    args+=(--output "$name" --mode "$pref" --pos "${x}x0")
    if [ "$first" -eq 1 ]; then args+=(--primary); first=0; fi
    x=$((x + w))
  done < <(read_outputs | sort -V)

  if [ "$changed" -eq 1 ] && [ "${#args[@]}" -gt 0 ]; then
    log "xrandr ${args[*]}"
    xrandr "${args[@]}" && restart_agent
  fi
}

calibrate() {
  local W H d
  read -r W H < <(xrandr --query | sed -n 's/^Screen 0:.*current \([0-9]*\) x \([0-9]*\),.*/\1 \2/p')
  [ -n "$W" ] && [ -n "$H" ] || return 0
  for d in "QEMU QEMU USB Tablet" "spice vdagent tablet"; do
    xinput list --id-only "$d" >/dev/null 2>&1 || continue
    if xinput set-prop "$d" "Evdev Axis Calibration" 0 $((W - 1)) 0 $((H - 1)) 2>/dev/null; then
      log "calibrated '$d' -> ${W}x${H}"
      xinput set-prop "$d" "Coordinate Transformation Matrix" 1 0 0 0 1 0 0 0 1 2>/dev/null || true
    fi
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  until xrandr --query >/dev/null 2>&1; do sleep 1; done
  log "started on $DISPLAY"
  reconcile
  calibrate
  stdbuf -oL xev -root -event randr | while read -r line; do
    case "$line" in
      *RR*)
        while read -r -t 0.4 _; do :; done   # debounce a burst of events
        reconcile
        calibrate
        ;;
    esac
  done
fi
EOF
chmod +x "$BIN"

# 4) systemd user unit
cat > "$UNIT" <<EOF
[Unit]
Description=x-resize-multi: multi-monitor auto-resize for SPICE guests

[Service]
Type=simple
ExecStart=$BIN
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
EOF

# 5) optional evdev mapping
if [ "$USE_EVDEV" -eq 1 ]; then
  if [ -f "$CONF" ]; then
    echo "Keeping existing $CONF"
  else
    sudo mkdir -p "$CONF_DIR"
    sudo tee "$CONF" >/dev/null <<EOF
$MARK
Section "InputClass"
    Identifier "x-resize-multi tablets via evdev"
    MatchProduct "QEMU QEMU USB Tablet|spice vdagent tablet"
    MatchDevicePath "/dev/input/event*"
    Driver "evdev"
    Option "Mode" "Absolute"
EndSection
EOF
    echo "Wrote $CONF -- log out and back in (or reboot) to load it."
  fi
fi

systemctl --user daemon-reload
systemctl --user enable --now "$NAME.service"
echo
echo "Installed. Check:  systemctl --user status $NAME"
echo "Live log:          journalctl --user -u $NAME -f"
