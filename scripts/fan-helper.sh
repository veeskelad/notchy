#!/bin/sh
# Installs or removes the root helper that sets fan speed. Run as root: by Notchy (which asks for the
# administrator password), or by hand:
#   sudo sh fan-helper.sh install <path to NotchyFanHelper> <uid allowed to use it> [sha256 of the helper]
#   sudo sh fan-helper.sh uninstall
#
# The helper is copied out of the app, owned by root: the one in /Applications can be changed by any
# program of the user, and launchd must not run that as root. The checksum is taken from the root-owned copy.

set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
LABEL=com.notchy.fans
TOOL=/Library/PrivilegedHelperTools/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist
LOG=/var/log/$LABEL.log

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }

# SIGTERM: the helper hands the fans back to macOS before it exits.
stop_helper() {
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    n=0
    while launchctl print "system/$LABEL" >/dev/null 2>&1 && [ $n -lt 25 ]; do sleep 0.2; n=$((n + 1)); done
}

case "${1:-}" in
install)
    SRC="${2:?path to NotchyFanHelper}"
    ALLOWED="${3:?uid}"
    case "$ALLOWED" in ''|*[!0-9]*) echo "bad uid" >&2; exit 1 ;; esac
    [ -f "$SRC" ] || { echo "no helper at $SRC" >&2; exit 1; }
    [ -d /Library/PrivilegedHelperTools ] || install -d -o root -g wheel -m 1755 /Library/PrivilegedHelperTools
    install -o root -g wheel -m 700 "$SRC" "$TOOL.new"
    if [ -n "${4:-}" ] && [ "$(shasum -a 256 < "$TOOL.new" | cut -d' ' -f1)" != "$4" ]; then
        rm -f "$TOOL.new"
        echo "the helper changed since it was checked" >&2
        exit 1
    fi
    stop_helper
    chmod 755 "$TOOL.new"
    mv -f "$TOOL.new" "$TOOL"
    umask 022
    cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>$TOOL</string><string>--uid</string><string>$ALLOWED</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>1</integer>
    <key>StandardOutPath</key><string>$LOG</string>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLISTEOF
    chown root:wheel "$PLIST"
    chmod 644 "$PLIST"
    launchctl enable "system/$LABEL"
    launchctl bootstrap system "$PLIST"
    ;;
uninstall)
    stop_helper
    rm -f "$PLIST" "$TOOL" "$LOG" "/var/run/$LABEL.sock"
    ;;
*)
    echo "usage: fan-helper.sh install <helper> <uid> | uninstall" >&2
    exit 1
    ;;
esac
