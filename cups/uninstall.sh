#!/bin/bash
#
# Remove the Phomemo A285M CUPS driver and its LaunchAgent.
#
#   sudo ./cups/uninstall.sh
#
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run with sudo: sudo $0" >&2
    exit 1
fi

QUEUE="${A285M_QUEUE:-Phomemo_A285M}"
TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
    TARGET_USER="$(stat -f '%Su' /dev/console)"
fi

TARGET_UID="$(id -u "$TARGET_USER")"
TARGET_HOME="$(dscl . -read "/Users/$TARGET_USER" NFSHomeDirectory | awk '{print $2}')"
AGENT_LABEL="com.phomemo.a285m.daemon"
AGENT_PLIST="$TARGET_HOME/Library/LaunchAgents/$AGENT_LABEL.plist"

echo "==> Removing CUPS queue $QUEUE"
lpadmin -x "$QUEUE" >/dev/null 2>&1 || true

echo "==> Stopping daemon"
launchctl asuser "$TARGET_UID" launchctl bootout "gui/$TARGET_UID/$AGENT_LABEL" \
    >/dev/null 2>&1 || true
rm -f "$AGENT_PLIST"

echo "==> Removing files"
rm -rf /usr/local/libexec/a285m
rm -f /usr/local/bin/a285m
rm -f /usr/libexec/cups/filter/rastertoa285m
rm -f /usr/libexec/cups/backend/a285m
rm -f /Library/Printers/PPDs/Contents/Resources/Phomemo-A285M.ppd

echo
echo "Removed. The Bluetooth permission entry for a285m may remain in"
echo "System Settings > Privacy & Security > Bluetooth; remove it there if"
echo "you want a completely clean uninstall."
