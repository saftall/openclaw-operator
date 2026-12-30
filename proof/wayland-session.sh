#!/bin/bash
# Runs a command inside a headless GNOME Wayland desktop with the real portal services. Start it with dbus-run-session.
export XDG_RUNTIME_DIR=$(mktemp -d /tmp/xrd-XXXX) XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=GNOME XDG_SESSION_DESKTOP=gnome GDK_BACKEND=wayland; chmod 700 $XDG_RUNTIME_DIR; unset DISPLAY WAYLAND_DISPLAY; L=/tmp/wl; mkdir -p $L
gsettings set org.gnome.shell welcome-dialog-last-shown-version 99 2>/dev/null
gnome-shell --headless --wayland --virtual-monitor 1280x800 >$L/shell.log 2>&1 &
for i in $(seq 60); do [ -S $XDG_RUNTIME_DIR/wayland-0 ] && gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell --method org.freedesktop.DBus.Peer.Ping >/dev/null 2>&1 && break; sleep 1; done
export WAYLAND_DISPLAY=wayland-0; for x in 0 1 2; do [ -S /tmp/.X11-unix/X$x ] && export DISPLAY=:$x && break; done; XAUTHORITY=$(ls $XDG_RUNTIME_DIR/.mutter-Xwaylandauth.* 2>/dev/null | head -1); [ -n "$XAUTHORITY" ] && export XAUTHORITY
dbus-update-activation-environment --all >/dev/null 2>&1
/usr/libexec/xdg-permission-store >$L/store.log 2>&1 & /usr/libexec/xdg-desktop-portal-gnome >$L/portal-gnome.log 2>&1 & sleep 2; /usr/libexec/xdg-desktop-portal -r >$L/portal.log 2>&1 & sleep 3
echo "$(gnome-shell --version), xdg-desktop-portal $(dpkg-query -W -f '${Version}' xdg-desktop-portal), xdg-desktop-portal-gnome $(dpkg-query -W -f '${Version}' xdg-desktop-portal-gnome), wayland socket: $(ls $XDG_RUNTIME_DIR | grep -c '^wayland-0$')"
echo "portal Screenshot version: $(gdbus call --session --dest org.freedesktop.portal.Desktop --object-path /org/freedesktop/portal/desktop --method org.freedesktop.DBus.Properties.Get org.freedesktop.portal.Screenshot version 2>&1 | head -2)"
gnome-calculator >$L/app.log 2>&1 & sleep 4
"$@"; r=$?; [ $r = 0 ] || for f in $L/*.log; do echo "--- $f"; tail -25 $f; done; exit $r
