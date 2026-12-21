#!/bin/bash
# Cleanly uninstall claude-killswitch without disturbing Apple PF rules.
# Verifies daemon removal, empty sub-anchor ruleset, and PF reference token release
# before deleting recovery files.
set -euo pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

PURGE=0
usage() {
    /bin/cat <<'EOF'
Uninstall claude-killswitch cleanly from macOS

Usage:
  sudo ./uninstall.sh [--purge]

Options:
  --purge     Also remove /etc/claude-killswitch.conf and /Library/Logs/claude-killswitch
  -h, --help  Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --purge) PURGE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "ERROR: Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ "$(/usr/bin/id -u)" -ne 0 ]]; then
    echo "Please run with sudo: sudo $0" >&2
    exit 1
fi

LABEL="local.claude-killswitch"
ANCHOR_NAME="com.apple/050.ClaudeKillSwitch"
INSTALL_DIR="/Library/PrivilegedHelperTools/claude-killswitch"
CONFIG_DST="/etc/claude-killswitch.conf"
ANCHOR_DST="/etc/pf.anchors/local.claude-killswitch"
PLIST_DST="/Library/LaunchDaemons/${LABEL}.plist"
SBIN_LINK="/usr/local/sbin/claude-killswitch"
GATE_LINK="/usr/local/bin/claude-gate"
LOG_DIR="/Library/Logs/claude-killswitch"
TOKEN_FILE="/var/run/claude-killswitch.token"
ARMED_FILE="/var/run/claude-killswitch.armed"
STATS_FILE="/var/run/claude-killswitch.stats"
DISABLED_FILE="/var/db/claude-killswitch.disabled"
LOCK_DIR="/var/run/claude-killswitch.lock"
TEST_LOCK_DIR="/var/run/claude-killswitch-test.lock"
PFCTL="/sbin/pfctl"

# 1. Stop LaunchDaemon first and verify it is unloaded
if /bin/launchctl print "system/${LABEL}" >/dev/null 2>&1; then
    /bin/launchctl bootout "system/${LABEL}" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if ! /bin/launchctl print "system/${LABEL}" >/dev/null 2>&1; then
            break
        fi
        /bin/sleep 0.5
    done
    if /bin/launchctl print "system/${LABEL}" >/dev/null 2>&1; then
        echo "ERROR: LaunchDaemon system/${LABEL} is still loaded; aborting uninstall" >&2
        exit 1
    fi
fi

# 2. Disarm & flush our anchor directly (works even if installed script was already deleted)
if [[ -x "${INSTALL_DIR}/claude-killswitch" && ! -L "${INSTALL_DIR}/claude-killswitch" ]]; then
    "${INSTALL_DIR}/claude-killswitch" off
else
    "$PFCTL" -a "$ANCHOR_NAME" -F all
    if [[ -f "$TOKEN_FILE" && ! -L "$TOKEN_FILE" ]]; then
        tok="$(/usr/bin/tr -d '[:space:]' < "$TOKEN_FILE" 2>/dev/null || true)"
        if [[ "$tok" =~ ^[0-9]+$ ]] && "$PFCTL" -s References 2>/dev/null | /usr/bin/awk -v t="$tok" '("" $3) == ("" t) { f=1 } END { exit !f }'; then
            "$PFCTL" -X "$tok"
            if "$PFCTL" -s References 2>/dev/null | /usr/bin/awk -v t="$tok" '("" $3) == ("" t) { f=1 } END { exit !f }'; then
                echo "ERROR: PF token $tok still active after pfctl -X; aborting uninstall" >&2
                exit 1
            fi
        fi
    fi
fi

# 3. Verify our anchor is empty before deleting recovery files
rem="$("$PFCTL" -a "$ANCHOR_NAME" -sr 2>/dev/null | /usr/bin/grep -cE '^(block|pass) ' || true)"
if [[ "${rem:-0}" -ne 0 ]]; then
    echo "ERROR: Anchor $ANCHOR_NAME still has $rem rules; refusing to delete files" >&2
    exit 1
fi

# Only remove convenience symlinks if they point into our canonical install directory
if [[ -L "$SBIN_LINK" && "$(/usr/bin/readlink "$SBIN_LINK" 2>/dev/null || true)" == "${INSTALL_DIR}/claude-killswitch" ]]; then
    /bin/rm -f "$SBIN_LINK"
fi
if [[ -L "$GATE_LINK" && "$(/usr/bin/readlink "$GATE_LINK" 2>/dev/null || true)" == "${INSTALL_DIR}/claude-gate" ]]; then
    /bin/rm -f "$GATE_LINK"
fi

/bin/rm -rf "$PLIST_DST" "$ANCHOR_DST" "$INSTALL_DIR" \
    "$ARMED_FILE" "$STATS_FILE" "$TOKEN_FILE" "$DISABLED_FILE" "$LOCK_DIR" "$TEST_LOCK_DIR"

if [[ "$PURGE" -eq 1 ]]; then
    /bin/rm -rf "$CONFIG_DST" "$LOG_DIR"
    echo "Uninstalled $LABEL cleanly (including config and logs) and verified empty anchor + released PF reference."
else
    echo "Uninstalled $LABEL cleanly and verified empty anchor + released PF reference."
    echo "Note: $CONFIG_DST and $LOG_DIR were preserved (re-run with --purge to remove)."
fi
