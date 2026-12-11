#!/bin/bash
#
# Install the Phomemo A285M CUPS driver.
#
# The CUPS scheduler runs as _cups and cannot hold a Bluetooth permission for
# the user's session. The driver therefore uses two local pieces:
#
#   CUPS filter  -> LZO/A285M protocol stream
#   CUPS backend -> forwards that stream to 127.0.0.1:9100
#   LaunchAgent  -> owns the BLE connection and sends the job to the printer
#
# Run this script with sudo from your normal account:
#
#   sudo ./cups/install.sh
#
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run with sudo: sudo $0" >&2
    exit 1
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
QUEUE="${A285M_QUEUE:-Phomemo_A285M}"

TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
    TARGET_USER="$(stat -f '%Su' /dev/console)"
fi
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
    echo "Could not determine the logged-in user. Run from your account with sudo." >&2
    exit 1
fi

TARGET_UID="$(id -u "$TARGET_USER")"
TARGET_HOME="$(dscl . -read "/Users/$TARGET_USER" NFSHomeDirectory | awk '{print $2}')"
LOG="$TARGET_HOME/Library/Logs/a285m-daemon.log"
APP="/usr/local/libexec/a285m/A285M.app"
AGENT_LABEL="com.phomemo.a285m.daemon"
AGENT_PLIST="$TARGET_HOME/Library/LaunchAgents/$AGENT_LABEL.plist"

if [[ ! -x "$ROOT/build/a285m" || ! -x "$ROOT/build/rastertoa285m" ]]; then
    echo "Build the driver first: make -C \"$ROOT\" all cups" >&2
    exit 1
fi

echo "==> Installing command-line tool"
install -d /usr/local/bin
install -m 755 "$ROOT/build/a285m" /usr/local/bin/a285m

echo "==> Installing Bluetooth daemon app"
install -d "$APP/Contents/MacOS"
install -m 644 "$ROOT/cups/A285M-Info.plist" "$APP/Contents/Info.plist"
install -m 755 "$ROOT/build/a285m" "$APP/Contents/MacOS/a285m"
codesign --force --deep --sign - "$APP"

echo "==> Installing CUPS filter and backend"
install -d /usr/libexec/cups/filter /usr/libexec/cups/backend
install -m 755 "$ROOT/build/rastertoa285m" /usr/libexec/cups/filter/rastertoa285m
install -m 755 "$ROOT/cups/backend/a285m" /usr/libexec/cups/backend/a285m

echo "==> Installing PPD"
install -d /Library/Printers/PPDs/Contents/Resources
install -m 644 "$ROOT/cups/Phomemo-A285M.ppd" \
    /Library/Printers/PPDs/Contents/Resources/Phomemo-A285M.ppd

echo "==> Installing LaunchAgent for $TARGET_USER"
install -d -o "$TARGET_USER" -g staff "$TARGET_HOME/Library/LaunchAgents"
install -d -o "$TARGET_USER" -g staff "$TARGET_HOME/Library/Logs"
sed "s|__LOG__|$LOG|g" "$ROOT/cups/com.phomemo.a285m.daemon.plist" > "$AGENT_PLIST"
chown "$TARGET_USER":staff "$AGENT_PLIST"
chmod 644 "$AGENT_PLIST"

launchctl asuser "$TARGET_UID" launchctl bootout "gui/$TARGET_UID/$AGENT_LABEL" \
    >/dev/null 2>&1 || true
launchctl asuser "$TARGET_UID" launchctl bootstrap "gui/$TARGET_UID" "$AGENT_PLIST"
launchctl asuser "$TARGET_UID" launchctl enable "gui/$TARGET_UID/$AGENT_LABEL"

echo "==> Configuring CUPS queue: $QUEUE"
lpadmin -p "$QUEUE" -E -v a285m:/ \
    -P /Library/Printers/PPDs/Contents/Resources/Phomemo-A285M.ppd \
    -D "Phomemo A285M" -L "Bluetooth LE"
lpadmin -p "$QUEUE" -o printer-is-shared=false >/dev/null 2>&1 || true
cupsenable "$QUEUE" >/dev/null 2>&1 || true
cupsaccept "$QUEUE" >/dev/null 2>&1 || true

cat <<EOF

Installed.

  Queue:  $QUEUE
  Test:   lp -d $QUEUE -o fit-to-page /path/to/document.pdf

The user LaunchAgent starts the BLE daemon when a job arrives on 127.0.0.1:9100.
If macOS asks for Bluetooth permission for "a285m", approve it under System Settings > Privacy & Security > Bluetooth.

Useful commands:
  lpstat -p $QUEUE
  lpoptions -p $QUEUE -l
  tail -f "$LOG"
  launchctl print gui/$TARGET_UID/$AGENT_LABEL

The queue is A4-only (210 x 297 mm). Use:
  Roll:   Media Type = Roll; auto-crop trims blank top/bottom margins.
  Sheet:  Media Type = Sheet; prints the full A4 area with no roll feed.
For Letter-size documents, use -o fit-to-page.

EOF
