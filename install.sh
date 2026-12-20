#!/bin/bash
# Install claude-killswitch on macOS (root-owned LaunchDaemon + PF pure-deny sub-anchor).
# Usage: sudo ./install.sh --tun-if <utunN> [options]
set -euo pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
umask 022
SCRIPT_DIR="$(cd "$(/usr/bin/dirname "$0")" && pwd)"

TUN_IF=""
AUTO_DETECT=0
CUSTOM_CONFIG=""
FORCE_CONFIG=0
NO_TAILNET=0
ALLOW_OFFLINE=0

usage() {
    /bin/cat <<'EOF'
Install claude-killswitch (independent macOS XNU PF Kill Switch)

Usage:
  sudo ./install.sh --tun-if <utunN> [options]
  sudo ./install.sh --auto [options]

Options:
  --tun-if <utunN>       Pinned proxy TUN interface (e.g. utun1024)
  --auto                 Auto-detect a single active 198.18.x.x Fake-IP TUN interface
  --config <path>        Install a prepared claude-killswitch.conf to /etc/claude-killswitch.conf
  --no-tailnet           Exclude Tailscale ranges (100.64.0.0/10, fd7a:115c:a1e0::/48) from local tables
  --force-config         Overwrite an existing /etc/claude-killswitch.conf with defaults + flags
  --allow-offline        Install and arm even if the pinned TUN interface is currently DOWN
  -h, --help             Show this help message

Tip: Run `./bin/claude-killswitch detect` (no sudo needed) first to identify your proxy TUN interface
     and confirm your proxy core runs as uid=0 (root).
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tun-if)
            if [[ $# -lt 2 ]] || ! [[ "$2" =~ ^utun[0-9]+$ ]]; then
                echo "ERROR: Invalid --tun-if value (expected ^utun[0-9]+$)" >&2
                exit 2
            fi
            TUN_IF="$2"
            shift 2
            ;;
        --auto)
            AUTO_DETECT=1
            shift
            ;;
        --config)
            if [[ $# -lt 2 || ! -f "$2" || -L "$2" ]]; then
                echo "ERROR: --config requires an existing regular file" >&2
                exit 2
            fi
            CUSTOM_CONFIG="$2"
            shift 2
            ;;
        --no-tailnet)
            NO_TAILNET=1
            shift
            ;;
        --force-config)
            FORCE_CONFIG=1
            shift
            ;;
        --allow-offline)
            ALLOW_OFFLINE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ "$FORCE_CONFIG" -eq 1 && -z "$TUN_IF" && "$AUTO_DETECT" -ne 1 && -z "$CUSTOM_CONFIG" ]]; then
    echo "ERROR: --force-config requires explicit --tun-if <utunN>, --auto, or --config <path>." >&2
    exit 2
fi

if [[ "$(/usr/bin/id -u)" -ne 0 ]]; then
    echo "Please run with sudo (e.g. sudo $0 --tun-if utun1024 or sudo $0 --auto)" >&2
    exit 1
fi

# Verify Xcode Command Line Tools / working /usr/bin/python3 before invoking it
if ! /usr/bin/xcode-select -p >/dev/null 2>&1 || ! /usr/bin/python3 -c 'import ipaddress' >/dev/null 2>&1; then
    echo "ERROR: Working /usr/bin/python3 (Xcode Command Line Tools) is required." >&2
    echo "Install it first with: xcode-select --install" >&2
    exit 1
fi

LABEL="local.claude-killswitch"
INSTALL_DIR="/Library/PrivilegedHelperTools/claude-killswitch"
CANONICAL_BIN="${INSTALL_DIR}/claude-killswitch"
CANONICAL_GATE="${INSTALL_DIR}/claude-gate"
CONFIG_DST="/etc/claude-killswitch.conf"
ANCHOR_DST="/etc/pf.anchors/local.claude-killswitch"
PLIST_DST="/Library/LaunchDaemons/${LABEL}.plist"
SBIN_LINK="/usr/local/sbin/claude-killswitch"
GATE_LINK="/usr/local/bin/claude-gate"
LOG_DIR="/Library/Logs/claude-killswitch"
DISABLED_FILE="/var/db/claude-killswitch.disabled"
ARMED_FILE="/var/run/claude-killswitch.armed"

# Verify every existing directory in a path's ancestor chain is root-owned (uid=0),
# not group/world-writable, and not a symlink (protects against Intel Homebrew /usr/local hijacks).
# Note: /etc -> private/etc and /var -> private/var are macOS system symlinks, so resolve them first.
verify_root_owned_chain() {
    local target="$1"
    case "$target" in
        /etc|/etc/*) target="/private${target}" ;;
        /var|/var/*) target="/private${target}" ;;
    esac
    local cur="$target"
    while [[ "$cur" != "/" && -n "$cur" ]]; do
        if [[ -e "$cur" || -L "$cur" ]]; then
            if [[ -L "$cur" ]]; then
                return 1
            fi
            local owner perm
            owner="$(/usr/bin/stat -f '%u' "$cur" 2>/dev/null || echo -1)"
            perm="$(/usr/bin/stat -f '%Lp' "$cur" 2>/dev/null || echo 777)"
            if [[ "$owner" != "0" ]]; then
                return 1
            fi
            if [[ "$perm" =~ [2367].$ || "$perm" =~ [2367]$ ]]; then
                return 1
            fi
        fi
        cur="$(/usr/bin/dirname "$cur")"
    done
    return 0
}

# Require strictly root-owned, non-symlinked chains for all privileged runtime targets
for p in "$INSTALL_DIR" "$CONFIG_DST" "$ANCHOR_DST" "$PLIST_DST" "$LOG_DIR"; do
    if ! verify_root_owned_chain "$p"; then
        echo "ERROR: Target path failed root-ownership/symlink security check: $p" >&2
        exit 1
    fi
done

detect_single_fakeip_tun() {
    /usr/bin/python3 - <<'PY'
import re, subprocess, sys
out = subprocess.check_output(["/sbin/ifconfig"], text=True, errors="ignore")
cands = []
for blk in re.split(r"(?m)^(?=[a-zA-Z0-9._-]+: )", out):
    m = re.match(r"^(utun\d+):", blk)
    if not m:
        continue
    v4s = re.findall(r"\binet\s+([0-9.]+)", blk)
    if any(ip.startswith("198.18.") or ip.startswith("198.19.") for ip in v4s):
        cands.append(m.group(1))
if len(cands) == 1:
    print(cands[0])
    sys.exit(0)
elif len(cands) == 0:
    sys.stderr.write("ERROR: --auto found no active 198.18.x.x Fake-IP TUN interface.\n")
    sys.stderr.write("Enable TUN mode in your proxy client or pass --tun-if <utunN> explicitly.\n")
    sys.exit(1)
else:
    sys.stderr.write(f"ERROR: --auto found multiple Fake-IP TUN interfaces: {', '.join(cands)}.\n")
    sys.stderr.write("Pass --tun-if <utunN> explicitly so the Kill Switch pins the right interface.\n")
    sys.exit(1)
PY
}

if [[ "$AUTO_DETECT" -eq 1 && -z "$TUN_IF" ]]; then
    TUN_IF="$(detect_single_fakeip_tun)"
fi

TMP="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$TMP"' EXIT

# Assemble target config cleanly (preserving existing user settings on upgrade unless --force-config or --config)
if [[ -n "$CUSTOM_CONFIG" ]]; then
    /bin/cp "$CUSTOM_CONFIG" "$TMP/claude-killswitch.conf"
elif [[ -f "$CONFIG_DST" && "$FORCE_CONFIG" -eq 0 ]]; then
    /bin/cp "$CONFIG_DST" "$TMP/claude-killswitch.conf"
    echo "Preserving existing $CONFIG_DST (pass --force-config to reset from template)."
else
    /bin/cp "${SCRIPT_DIR}/config/claude-killswitch.conf.example" "$TMP/claude-killswitch.conf"
fi

# Apply explicit CLI overrides and detect duplicate keys early
/usr/bin/python3 - "$TMP/claude-killswitch.conf" "$TUN_IF" "$NO_TAILNET" <<'PY'
import re, sys

cfg_path, tun_if, no_tailnet = sys.argv[1:4]
with open(cfg_path, "r", encoding="utf-8") as f:
    lines = f.read().splitlines()

seen = set()
for idx, ln in enumerate(lines, 1):
    s = ln.strip()
    if not s or s.startswith("#"):
        continue
    if "=" in s:
        k = s.split("=", 1)[0].strip()
        if k in seen:
            raise SystemExit(f"ERROR: Duplicate key '{k}' at line {idx} of {cfg_path}")
        seen.add(k)

def set_key(lines, key, val):
    pat = re.compile(rf"^\s*{re.escape(key)}\s*=")
    replaced = False
    out = []
    for ln in lines:
        if not replaced and pat.match(ln):
            out.append(f"{key}={val}")
            replaced = True
        else:
            out.append(ln)
    if not replaced:
        out.append(f"{key}={val}")
    return out

if tun_if:
    lines = set_key(lines, "TUN_IF", tun_if)
if no_tailnet == "1":
    lines = set_key(lines, "ALLOW_TAILNET", "0")

with open(cfg_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
PY

if [[ -z "$TUN_IF" && -z "$CUSTOM_CONFIG" && ! -f "$CONFIG_DST" ]]; then
    echo "ERROR: Please specify --tun-if <utunN>, --auto, or --config <path>." >&2
    echo "Tip: run '${SCRIPT_DIR}/bin/claude-killswitch detect' first to inspect your active TUN interface." >&2
    exit 2
fi

RESOLVED_TUN_IF="$(/usr/bin/python3 -c '
import re, sys
for ln in open(sys.argv[1], encoding="utf-8"):
    m = re.match(r"^\s*TUN_IF\s*=\s*(.*)\s*$", ln)
    if m:
        print(m.group(1).strip().strip("\x27\""))
        break
' "$TMP/claude-killswitch.conf")"

if ! [[ "$RESOLVED_TUN_IF" =~ ^utun[0-9]+$ ]]; then
    echo "ERROR: Resolved TUN_IF='$RESOLVED_TUN_IF' is invalid (expected ^utun[0-9]+$)" >&2
    exit 2
fi

# Render PF anchor using the project's strict config validator & renderer
"${SCRIPT_DIR}/bin/claude-killswitch" render-anchor \
    --template "${SCRIPT_DIR}/config/claude-killswitch.pf.conf.tmpl" \
    --config "$TMP/claude-killswitch.conf" \
    --output "$TMP/anchor.conf"

# Strict dry-run syntax validation before touching system state
/sbin/pfctl -nf "$TMP/anchor.conf"
/usr/bin/plutil -lint "${SCRIPT_DIR}/config/local.claude-killswitch.plist.tmpl" >/dev/null

# Preflight: prevent accidentally taking a Mac offline when TUN is DOWN
TUN_INFO="$(/sbin/ifconfig "$RESOLVED_TUN_IF" 2>/dev/null || true)"
if ! /usr/bin/grep -Eq 'flags=.*<[^>]*UP[^>]*RUNNING[^>]*>' <<< "$TUN_INFO"; then
    if [[ "$ALLOW_OFFLINE" -ne 1 ]]; then
        echo "ERROR: Interface $RESOLVED_TUN_IF is not currently UP,RUNNING." >&2
        echo "       Arming this whole-machine Kill Switch without an active root-owned TUN proxy" >&2
        echo "       will block all non-root internet traffic on this Mac." >&2
        echo "       Enable your proxy TUN first, or pass --allow-offline to arm anyway." >&2
        exit 1
    fi
    echo "WARN: Installing with --allow-offline while $RESOLVED_TUN_IF is DOWN." >&2
fi

# Pre-arm connectivity baseline (used to auto-rollback via `off` if a non-root proxy gets blocked)
PRE_PROBE_USER="${SUDO_USER:-}"
PRE_PROBE_URL="$(/usr/bin/python3 -c '
import re, sys
url = "https://1.1.1.1/cdn-cgi/trace"
for ln in open(sys.argv[1], encoding="utf-8"):
    m = re.match(r"^\s*PROXY_TEST_URL\s*=\s*(.*)\s*$", ln)
    if m:
        val = m.group(1).strip().strip("\x27\"")
        if val:
            url = val
        break
print(url)
' "$TMP/claude-killswitch.conf")"
PRE_ONLINE=0
if [[ "$ALLOW_OFFLINE" -ne 1 && -n "$PRE_PROBE_USER" && "$PRE_PROBE_USER" != "root" ]]; then
    if /usr/bin/sudo -u "$PRE_PROBE_USER" /usr/bin/curl -q -fsS -o /dev/null --max-time 5 "$PRE_PROBE_URL" 2>/dev/null; then
        PRE_ONLINE=1
    fi
fi

/bin/mkdir -p "$INSTALL_DIR" "$LOG_DIR" /etc/pf.anchors
/bin/chmod 755 "$INSTALL_DIR" "$LOG_DIR"
/usr/bin/install -o root -g wheel -m 755 "${SCRIPT_DIR}/bin/claude-killswitch" "$CANONICAL_BIN"
/usr/bin/install -o root -g wheel -m 755 "${SCRIPT_DIR}/bin/claude-gate" "$CANONICAL_GATE"
/usr/bin/install -o root -g wheel -m 644 "${SCRIPT_DIR}/config/claude-killswitch.pf.conf.tmpl" "${INSTALL_DIR}/claude-killswitch.pf.conf.tmpl"
# Config is always installed 0600 root:wheel so MIHOMO_SECRET is never exposed to local users
/usr/bin/install -o root -g wheel -m 600 "$TMP/claude-killswitch.conf" "$CONFIG_DST"
/usr/bin/install -o root -g wheel -m 644 "$TMP/anchor.conf" "$ANCHOR_DST"
/usr/bin/install -o root -g wheel -m 644 "${SCRIPT_DIR}/config/local.claude-killswitch.plist.tmpl" "$PLIST_DST"

# Create optional convenience symlinks ONLY when /usr/local/{sbin,bin} are strictly root-owned
SBIN_LINKED=0
if [[ -d /usr/local/sbin ]] && verify_root_owned_chain "/usr/local/sbin" && [[ ! -e "$SBIN_LINK" || -L "$SBIN_LINK" ]]; then
    /bin/ln -sfh "$CANONICAL_BIN" "$SBIN_LINK"
    SBIN_LINKED=1
fi
GATE_LINKED=0
if [[ -d /usr/local/bin ]] && verify_root_owned_chain "/usr/local/bin" && [[ ! -e "$GATE_LINK" || -L "$GATE_LINK" ]]; then
    /bin/ln -sfh "$CANONICAL_GATE" "$GATE_LINK"
    GATE_LINKED=1
fi

# Clear any previous disable pause flag and cleanly cycle LaunchDaemon
/bin/rm -f "$DISABLED_FILE"
if /bin/launchctl print "system/${LABEL}" >/dev/null 2>&1; then
    /bin/launchctl bootout "system/${LABEL}" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if ! /bin/launchctl print "system/${LABEL}" >/dev/null 2>&1; then
            break
        fi
        /bin/sleep 0.5
    done
fi
/bin/launchctl bootstrap system "$PLIST_DST"
/bin/launchctl kickstart -k "system/${LABEL}" 2>/dev/null || true

# Wait up to 10s for daemon to pass live kernel verification and publish armed marker
VERIFIED=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if [[ -f "$ARMED_FILE" ]] && "$CANONICAL_BIN" verify >/dev/null 2>&1; then
        VERIFIED=1
        break
    fi
    /bin/sleep 1
done

"$CANONICAL_BIN" status

if [[ "$VERIFIED" -ne 1 ]]; then
    echo "" >&2
    echo "ERROR: $LABEL installed, but live PF kernel verification FAILED!" >&2
    echo "Check /Library/Logs/claude-killswitch/daemon.log and inspect PF state above." >&2
    exit 1
fi

# Post-arm connectivity guard: if the Mac was online before arming and immediately lost
# connectivity after arming, the proxy core is likely non-root or TUN_IF is wrong — auto-rollback!
if [[ "$PRE_ONLINE" -eq 1 ]]; then
    if ! /usr/bin/sudo -u "$PRE_PROBE_USER" /usr/bin/curl -q -fsS -o /dev/null --max-time 6 "$PRE_PROBE_URL" 2>/dev/null; then
        echo "" >&2
        echo "ERROR: Post-arm connectivity check failed ($PRE_PROBE_URL) even though it succeeded before arming!" >&2
        echo "       This usually means your proxy core is NOT running as root (uid=0) or TUN_IF=$RESOLVED_TUN_IF is wrong." >&2
        echo "       Auto-disarming via '$CANONICAL_BIN off' to restore your Mac's internet connectivity..." >&2
        "$CANONICAL_BIN" off || true
        exit 1
    fi
fi

echo ""
echo "Installed and verified $LABEL (tun_if=$RESOLVED_TUN_IF)."
echo "Canonical CLI: $CANONICAL_BIN"
if [[ "$SBIN_LINKED" -eq 1 ]]; then
    echo "Symlink CLI:   $SBIN_LINK"
else
    echo "Symlink CLI:   (skipped — /usr/local/sbin is absent or not root-owned; use canonical path above)"
fi
if [[ "$GATE_LINKED" -eq 1 ]]; then
    echo "Gate launcher: $GATE_LINK"
else
    echo "Gate launcher: $CANONICAL_GATE"
fi
echo "Config file:   $CONFIG_DST (0600 root:wheel; edit then run: sudo $CANONICAL_BIN reload)"
echo "Verify live:   sudo $CANONICAL_BIN test"
echo "Emergency off: sudo $CANONICAL_BIN off"
echo "Re-enable:     sudo $CANONICAL_BIN on"
echo "Uninstall:     sudo ${SCRIPT_DIR}/uninstall.sh"
