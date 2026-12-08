#!/usr/bin/env bash
# Run WC from a text console (a VT) with the DRM backend:
#
#   1. Log in on a VT (Ctrl+Alt+F2 next to Hyprland, or log out of Hyprland first)
#   2. ~/Projects/WC/tools/tty.sh                runs until you quit
#      ~/Projects/WC/tools/tty.sh 120            quits by itself after 120 s
#      ~/Projects/WC/tools/tty.sh 0 --exec foot  (more arguments go to wc)
#   3. Quit: Ctrl+Alt+Backspace (or MOD+Shift+Escape). Other VTs: Ctrl+Alt+F1..F12.
#
# Everything WC logs goes to ~/.cache/wc/tty.log, and it saves a screenshot after 6 s to
# ~/.cache/wc/tty-shot.png (the console shows nothing while WC owns the screen).
#
# Programs started over D-Bus or by systemd (DBusActivatable apps, portals, notification
# daemons) find the display through the systemd user environment, not ours. When no
# other compositor is running there, we point it at WC's socket while WC runs.
set -u
cd "$(dirname "$0")/.."
secs="${1:-0}"
[[ $# -gt 0 ]] && shift
out="$HOME/.cache/wc"
mkdir -p "$out"
args=(--drm --at 6 "shot:$out/tty-shot.png")
[[ "$secs" != 0 ]] && args+=(--exit-after "$secs")

# Is the display the user session knows about still alive?
host_wl=$(systemctl --user show-environment 2>/dev/null | sed -n 's/^WAYLAND_DISPLAY=//p')
share_env=1
if [[ -n "$host_wl" && -S "${XDG_RUNTIME_DIR:-/run/user/$UID}/$host_wl" ]]; then
	share_env=0
	echo "another compositor is running ($host_wl): D-Bus-started apps will still open there"
fi

echo "WC on $(tty), log in $out/tty.log"
echo "quit: Ctrl+Alt+Backspace   other VTs: Ctrl+Alt+F1..F12"
[[ "$secs" != 0 ]] && echo "(it quits by itself after $secs s)"
sleep 2
: >"$out/tty.log"
./build/wc "${args[@]}" "$@" >>"$out/tty.log" 2>&1 &
wc_pid=$!

if [[ $share_env == 1 ]]; then
	# wait for WC to say which socket it made, then publish it to the session
	for _ in $(seq 100); do
		sock=$(sed -n 's/.*Wayland socket: \([^ ]*\).*/\1/p' "$out/tty.log" | head -n1)
		[[ -n "$sock" ]] && break
		kill -0 "$wc_pid" 2>/dev/null || break
		sleep 0.1
	done
	if [[ -n "${sock:-}" ]]; then
		dbus-update-activation-environment --systemd WAYLAND_DISPLAY="$sock" XDG_CURRENT_DESKTOP=WC XDG_SESSION_TYPE=wayland 2>/dev/null
	fi
fi

wait "$wc_pid"
status=$?
if [[ $share_env == 1 && -n "${sock:-}" ]]; then
	systemctl --user unset-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP 2>/dev/null
fi
echo "WC exited with status $status. Last lines of the log:"
tail -n 15 "$out/tty.log"
