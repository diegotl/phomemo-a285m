#!/bin/bash

set -euo pipefail

check_only=false
if [[ "${1:-}" == --check ]]; then
    check_only=true
    shift
fi

target_user="${1:-$(/usr/bin/stat -f '%Su' /dev/console)}"
if ! target_uid="$(/usr/bin/id -u "$target_user")" ||
    [[ "$target_uid" == 0 ]] ||
    ! /bin/launchctl print "gui/$target_uid" >/dev/null 2>&1; then
    echo "Install the driver while signed in to the macOS desktop." >&2
    exit 1
fi
if $check_only; then
    exit 0
fi
if [[ $EUID -ne 0 ]]; then
    echo "Administrator privileges are required to configure the driver." >&2
    exit 1
fi

queue="${A285M_QUEUE:-Phomemo_A285M}"
label=com.phomemo.a285m.daemon
template="$(dirname "$0")/$label.plist"
ppd=/Library/Printers/PPDs/Contents/Resources/Phomemo-A285M.ppd

# Write files and load the agent as the target user. The system installer
# may be authorized by a different account from the logged-in user.
echo "==> Configuring the Bluetooth bridge for $target_user"
/bin/cat "$template" |
    /bin/launchctl asuser "$target_uid" /usr/bin/sudo -n -H -u "$target_user" \
    /bin/bash -euo pipefail -c '
        label="$1"
        agent_dir="$HOME/Library/LaunchAgents"
        log_dir="$HOME/Library/Logs"
        agent="$agent_dir/$label.plist"
        domain="gui/$(/usr/bin/id -u)"
        service="$domain/$label"
        /bin/mkdir -p "$agent_dir" "$log_dir"
        tmp="$(/usr/bin/mktemp -d "$agent_dir/.a285m-install.XXXXXX")"
        cleanup() {
            /bin/rm -f "$tmp/new.plist" "$tmp/old.plist"
            /bin/rmdir "$tmp"
        }
        trap cleanup EXIT
        /bin/cat > "$tmp/new.plist"
        /usr/bin/plutil -replace StandardOutPath -string "$log_dir/a285m-daemon.log" "$tmp/new.plist"
        /usr/bin/plutil -replace StandardErrorPath -string "$log_dir/a285m-daemon.log" "$tmp/new.plist"
        /bin/chmod 644 "$tmp/new.plist"

        if [[ -f "$agent" ]]; then
            /bin/cp -p "$agent" "$tmp/old.plist"
        fi
        /bin/launchctl bootout "$service" >/dev/null 2>&1 || true
        /bin/mv -f "$tmp/new.plist" "$agent"
        if ! { /bin/launchctl enable "$service" && /bin/launchctl bootstrap "$domain" "$agent"; }; then
            if [[ -f "$tmp/old.plist" ]]; then
                /bin/mv -f "$tmp/old.plist" "$agent"
                /bin/launchctl bootstrap "$domain" "$agent" || true
            else
                /bin/rm -f "$agent"
            fi
            exit 1
        fi
    ' configure-a285m "$label"

echo "==> Configuring CUPS queue: $queue"
/usr/sbin/lpadmin -p "$queue" -E -v a285m:/ -P "$ppd" \
    -D "Phomemo A285M" -L "Bluetooth LE" -o printer-is-shared=false
