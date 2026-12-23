#!/bin/bash
# Non-destructive static, template, config-security, and CLI test suite.
# Runs on macOS without sudo and NEVER modifies live PF rules or system files.
set -euo pipefail

ROOT_DIR="$(cd "$(/usr/bin/dirname "$0")/.." && pwd)"
KS_BIN="${ROOT_DIR}/bin/claude-killswitch"
GATE_BIN="${ROOT_DIR}/bin/claude-gate"
TMPL="${ROOT_DIR}/config/claude-killswitch.pf.conf.tmpl"
PLIST_TMPL="${ROOT_DIR}/config/local.claude-killswitch.plist.tmpl"
EXAMPLE_CONF="${ROOT_DIR}/config/claude-killswitch.conf.example"

PASS=0
FAIL=0

ok() {
    echo "  [PASS] $*"
    PASS=$((PASS + 1))
}

bad() {
    echo "  [FAIL] $*" >&2
    FAIL=$((FAIL + 1))
}

TMP="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$TMP"' EXIT

echo "=== 1. Shell Syntax (macOS /bin/bash -n), Plist Lint & ShellCheck ==="
for script in \
    "$KS_BIN" \
    "$GATE_BIN" \
    "${ROOT_DIR}/install.sh" \
    "${ROOT_DIR}/uninstall.sh" \
    "${ROOT_DIR}/tests/test_static.sh"; do
    if /bin/bash -n "$script"; then
        ok "bash -n $(basename "$script")"
    else
        bad "bash -n $(basename "$script")"
    fi
done

if /usr/bin/plutil -lint "$PLIST_TMPL" >/dev/null 2>&1; then
    ok "plutil -lint local.claude-killswitch.plist.tmpl"
else
    bad "plutil -lint local.claude-killswitch.plist.tmpl"
fi

# Compile-check every embedded Python heredoc and -c snippet across all shell scripts
if /usr/bin/python3 - "${KS_BIN}" "${GATE_BIN}" "${ROOT_DIR}/install.sh" "${ROOT_DIR}/uninstall.sh" <<'PY'
import ast, re, sys
total = 0
for path in sys.argv[1:]:
    text = open(path, encoding="utf-8").read()
    for m in re.finditer(r"<<'PY'\n(.*?)\nPY\b", text, re.S):
        total += 1
        ast.parse(m.group(1), filename=f"{path}:heredoc#{total}")
    for m in re.finditer(r"python3\s+-c\s+'\n?(.*?)\n?'", text, re.S):
        total += 1
        ast.parse(m.group(1), filename=f"{path}:dash_c#{total}")
if total < 15:
    raise SystemExit(f"Expected >=15 embedded Python snippets, found {total}")
PY
then
    ok "ast.parse verified all embedded Python snippets in claude-killswitch & install.sh"
else
    bad "Embedded Python syntax check failed"
fi

if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -S warning "$KS_BIN" "$GATE_BIN" "${ROOT_DIR}/install.sh" "${ROOT_DIR}/uninstall.sh" "${ROOT_DIR}/tests/test_static.sh"; then
        ok "shellcheck -S warning (all scripts)"
    else
        bad "shellcheck found warnings/errors"
    fi
else
    echo "  [INFO] shellcheck not installed locally; skipped (enforced in GitHub Actions CI)"
fi

echo "=== 2. PF Anchor Rendering & Real pfctl -nf Validation ==="
if "$KS_BIN" render-anchor --template "$TMPL" --config "$EXAMPLE_CONF" --output "$TMP/default.pf" \
    && /sbin/pfctl -nf "$TMP/default.pf" 2>/dev/null; then
    compiled="$(/sbin/pfctl -nvf "$TMP/default.pf" 2>/dev/null || true)"
    rules_count="$(printf '%s\n' "$compiled" | /usr/bin/grep -c '^block ' || true)"
    pass_count="$(printf '%s\n' "$compiled" | /usr/bin/grep -c '^pass ' || true)"
    if [[ "$rules_count" -eq 19 && "$pass_count" -eq 0 ]] \
        && /usr/bin/grep -q '100.64.0.0/10' "$TMP/default.pf" \
        && /usr/bin/grep -q '^block .*user >= 1' <<< "$compiled" \
        && ! /usr/bin/grep -q '^block .*user != 0' <<< "$compiled"; then
        ok "Default anchor renders 19 pure-deny rules (0 pass, Tailnet enabled, user >= 1)"
    else
        bad "Default anchor unexpected rule counts/content (block=$rules_count pass=$pass_count)"
    fi
else
    bad "Default anchor render or pfctl -nf failed"
fi

/usr/bin/python3 - "$TMP/custom.conf" <<'PY'
import sys
content = (
    'TUN_IF="utun1500"\r\n'
    "ALLOW_TAILNET='0'\r\n"
    'EXTRA_BLOCK_V4=203.0.113.0/24, 198.51.100.42/32\r\n'
    'EXTRA_BLOCK_V6=2001:db8:abcd::/48\r\n'
    'CLAUDE_GROUP="Claude"\r\n'
    'ALLOWED_CLAUDE_NODES="res-1,res-2"\r\n'
    'FORBIDDEN_EGRESS_IPS="198.51.100.10,203.0.113.20"\r\n'
    'EXPECTED_CLAUDE_LOC=US\r\n'
    'VERIFY_ANTHROPIC_TRACE=never\r\n'
    'MIHOMO_API="http://127.0.0.1:9097"\r\n'
)
with open(sys.argv[1], "wb") as f:
    f.write(content.encode("utf-8"))
PY

if "$KS_BIN" render-anchor --template "$TMPL" --config "$TMP/custom.conf" --output "$TMP/custom.pf" \
    && /sbin/pfctl -nf "$TMP/custom.pf" 2>/dev/null; then
    if /usr/bin/grep -q 'tun_if = "utun1500"' "$TMP/custom.pf" \
        && ! /usr/bin/grep -q '100.64.0.0/10' "$TMP/custom.pf" \
        && /usr/bin/grep -q '203.0.113.0/24' "$TMP/custom.pf" \
        && /usr/bin/grep -q '198.51.100.42/32' "$TMP/custom.pf" \
        && /usr/bin/grep -q '2001:db8:abcd::/48' "$TMP/custom.pf"; then
        ok "Custom CRLF/quoted config renders cleanly with ALLOW_TAILNET=0 & extra CIDRs"
    else
        bad "Custom rendered anchor missing expected entries or leaked Tailnet"
    fi
else
    bad "Custom anchor render or pfctl -nf failed"
fi

echo "=== 3. Config Parser Security Negative Tests ==="
expect_reject() {
    local label="$1" body="$2" safe_name f
    safe_name="$(printf '%s' "$label" | /usr/bin/tr -cd 'A-Za-z0-9')"
    f="${TMP}/bad_${safe_name}.conf"
    printf '%s\n' "$body" > "$f"
    if "$KS_BIN" render-anchor --template "$TMPL" --config "$f" --output "$TMP/should_not_exist.pf" >/dev/null 2>&1; then
        bad "Expected rejection for: $label"
    else
        ok "Rejected unsafe/invalid config: $label"
    fi
}

PWN_MARKER="$TMP/pwned"
expect_reject "command substitution in TUN_IF" "TUN_IF=\$(touch $PWN_MARKER)"
if [[ -e "$PWN_MARKER" ]]; then
    bad "CRITICAL: shell command executed while parsing config!"
else
    ok "Confirmed zero shell command execution during config parse"
fi

expect_reject "invalid TUN_IF name" "TUN_IF=en0"
expect_reject "unknown config key" "TUN_IF=utun1024
EVIL_KEY=1"
expect_reject "duplicate config key" "TUN_IF=utun1024
TUN_IF=utun1500"
expect_reject "invalid ALLOW_TAILNET" "TUN_IF=utun1024
ALLOW_TAILNET=yes"
expect_reject "IPv6 in EXTRA_BLOCK_V4" "TUN_IF=utun1024
EXTRA_BLOCK_V4=2001:db8::/32"
expect_reject "PF injection in EXTRA_BLOCK_V4" "TUN_IF=utun1024
EXTRA_BLOCK_V4=1.2.3.4/32 } ; pass out all ; {"
expect_reject "non-loopback MIHOMO_API" "TUN_IF=utun1024
MIHOMO_API=http://198.51.100.5:9090"
expect_reject "invalid EXPECTED_CLAUDE_LOC" "TUN_IF=utun1024
EXPECTED_CLAUDE_LOC=USA"

/bin/ln -sf "$EXAMPLE_CONF" "$TMP/symlink.conf"
if "$KS_BIN" render-anchor --template "$TMPL" --config "$TMP/symlink.conf" --output "$TMP/sym.pf" >/dev/null 2>&1; then
    bad "Expected symlinked config rejection"
else
    ok "Rejected symlinked config file"
fi

echo "=== 4. Unit Regression Tests (Empty Anchor Pipefail, Perm Regex, Parent Regex, Token String Compare, Status Export, Table Reload) ==="
# 4a. Regression test for empty-anchor grep exit 1 under `set -euo pipefail`
if /bin/bash -c 'set -euo pipefail; rem="$(printf "" | /usr/bin/grep -cE "^(block|pass) " || true)"; [[ "${rem:-0}" -eq 0 ]]'; then
    ok "Empty-anchor rule count safely returns 0 under set -euo pipefail"
else
    bad "Empty-anchor rule count aborted under set -euo pipefail"
fi

# 4b. Parent anchor regex must match `anchor "com.apple/*"` and NOT `scrub-anchor "com.apple/*"`
if /usr/bin/grep -Eq '^anchor "com\.apple/\*"' <<< 'scrub-anchor "com.apple/*"'; then
    bad "Parent anchor regex false-matched scrub-anchor"
elif /usr/bin/grep -Eq '^anchor "com\.apple/\*"' <<< $'scrub-anchor "com.apple/*"\nanchor "com.apple/*"'; then
    ok "Parent anchor regex matches anchor \"com.apple/*\" and ignores scrub-anchor"
else
    bad "Parent anchor regex failed to match valid anchor line"
fi

# 4c. Permission regex unit tests (writable and secret-accessible bits)
if /bin/bash -c '
    set -euo pipefail
    is_w() { [[ "$1" =~ [2367].$ || "$1" =~ [2367]$ ]]; }
    is_a() { ! [[ "$1" =~ ^[0-7]00$ ]]; }
    for m in 600 400 644 755 1755 0; do ! is_w "$m" || exit 1; done
    for m in 664 620 602 666 775 1777 60 6; do is_w "$m" || exit 1; done
    for m in 600 400; do ! is_a "$m" || exit 1; done
    for m in 640 604 644 664 755; do is_a "$m" || exit 1; done
'; then
    ok "Permission-bit regex checks verified across safe & unsafe modes"
else
    bad "Permission-bit regex unit test failed"
fi

# 4d. 64-bit PF token forced string comparison in awk (exceeds IEEE-754 double precision)
if printf '  101  18446744073709551614\n' | /usr/bin/awk -v t="18446744073709551615" '("" $2) == ("" t) { f=1 } END { exit !f }'; then
    bad "awk token comparison collided on distinct 64-bit integers"
elif printf '  101  18446744073709551615\n' | /usr/bin/awk -v t="18446744073709551615" '("" $2) == ("" t) { f=1 } END { exit !f }'; then
    ok "awk forced string token comparison preserves full 64-bit precision"
else
    bad "awk forced string token comparison failed on exact match"
fi

# 4e. Status export is refreshed on every arm outcome (fast path, full load, fail-closed, pause, off)
stats_calls="$(/usr/bin/grep -cE '^[[:space:]]+write_stats [01] ' "$KS_BIN" || true)"
if [[ "$stats_calls" -eq 5 ]] && /usr/bin/grep -q '^STATS_FILE="${RUN_DIR}/claude-killswitch.stats"$' "$KS_BIN" \
    && /usr/bin/grep -q '"\$STATS_FILE"' "${ROOT_DIR}/uninstall.sh"; then
    ok "write_stats wired into all 5 arm/off outcomes and removed by uninstall.sh"
else
    bad "write_stats call sites unexpected (found $stats_calls, expected 5) or uninstall.sh misses STATS_FILE"
fi

# 4f. write_stats output format, permissions, and reason sanitization (stubbed pfctl, no root)
/usr/bin/awk '/^write_stats\(\) \{/,/^}/' "$KS_BIN" > "$TMP/write_stats.fn"
/bin/cat > "$TMP/fake_pfctl" <<'EOF'
#!/bin/bash
printf '%s\n' 'block drop out log quick on ! utun1024 inet from any to <anthropic_v4>' \
    '  [ Evaluations: 10        Packets: 3         Bytes: 180         States: 0     ]'
EOF
/bin/chmod 755 "$TMP/fake_pfctl"
if /bin/bash -c '
    set -euo pipefail
    VERSION="9.9.9"; RUN_DIR="$1"; STATS_FILE="$1/out.stats"; TOKEN_FILE="$1/missing.token"
    PFCTL="$2"; ANCHOR_NAME="com.apple/050.ClaudeKillSwitch"
    pf_is_enabled() { return 0; }
    check_parent_attachment() { return 1; }
    token_status() { return 0; }
    anchor_tun_if() { echo utun1024; }
    source "$3"
    write_stats 0 "$(printf "line one\nline two")"
    # bash 3.2 errexit ignores a failing [[ ]], so every assertion exits explicitly
    f="$STATS_FILE"
    [[ "$(/usr/bin/stat -f "%Lp" "$f")" == "644" ]] || exit 1
    /usr/bin/grep -qx "# claude-killswitch stats v1" "$f" || exit 1
    /usr/bin/grep -qx "version=9.9.9" "$f" || exit 1
    /usr/bin/grep -qx "verified=0" "$f" || exit 1
    /usr/bin/grep -qx "reason=line one line two" "$f" || exit 1
    /usr/bin/grep -qx "pf_enabled=1" "$f" || exit 1
    /usr/bin/grep -qx "parent_attached=0" "$f" || exit 1
    /usr/bin/grep -qx "token_held=0" "$f" || exit 1
    /usr/bin/grep -qx "tun_if=utun1024" "$f" || exit 1
    /usr/bin/grep -qx -- "--- rules ---" "$f" || exit 1
    /usr/bin/grep -q "Packets: 3 " "$f" || exit 1
    /usr/bin/grep -qE "^updated_epoch=[0-9]+$" "$f" || exit 1
    if /bin/ls "$1"/.claude-ks-stats.* >/dev/null 2>&1; then exit 1; fi
' _ "$TMP" "$TMP/fake_pfctl" "$TMP/write_stats.fn"; then
    ok "write_stats emits v1 key=value header + raw pfctl -vsr, mode 0644, single-line reason, no temp leftovers"
else
    bad "write_stats output format/permissions regression"
fi

# 4g. Changing only table contents (rule text unchanged) must trigger a reload, and unchanged tables must not.
# Runs the real arm_locked against a fake pfctl whose "kernel" is a copy of the last loaded anchor file.
/usr/bin/awk '/^case "\$\{1:-\}" in$/{exit} {print}' "$KS_BIN" > "$TMP/ks_lib.sh"
/bin/cat > "$TMP/fake_pf_kernel" <<'EOF'
#!/bin/bash
# FAKE_PF_DIR/kernel.pf = anchor currently loaded; FAKE_PF_DIR/loads = one line per anchor load
K="$FAKE_PF_DIR/kernel.pf"
compiled() { [[ ! -f "$K" ]] || /sbin/pfctl -nvf "$K" 2>/dev/null; }
case "$*" in
    "-s info")       echo "Status: Enabled for 0 days 00:00:01" ;;
    "-sr")           echo 'anchor "com.apple/*" all' ;;
    "-s References") echo "  101  test  42" ;;
    "-nf "*|"-nvf "*) exec /sbin/pfctl "$@" ;;
    "-a "*" -f "*)   /bin/cp "$4" "$K"; echo load >> "$FAKE_PF_DIR/loads" ;;
    "-a "*" -sr"|"-a "*" -vsr") compiled | /usr/bin/grep '^block ' ;;
    "-a "*" -s Tables") compiled | /usr/bin/sed -n 's/^table <\([a-z0-9_]*\)>.*/\1/p' ;;
    "-a "*" -T show")
        # Real `pfctl -T show`: 3-space indent, one entry per line, kernel order (not file order)
        compiled | /usr/bin/sed -n "s/^table <$4> .*{ \(.*\) }\$/\1/p" | /usr/bin/tr ' ' '\n' \
            | /usr/bin/sort -r | /usr/bin/sed 's/^/   /' ;;
    "-k "*) ;;
    *) echo "fake pfctl: unexpected args: $*" >&2; exit 1 ;;
esac
EOF
/bin/chmod 755 "$TMP/fake_pf_kernel"
/bin/mkdir -p "$TMP/pf"
printf 'TUN_IF=utun1024\nEXTRA_BLOCK_V4=203.0.113.0/24,198.51.100.42/32\n' > "$TMP/tbl_v4.conf"
printf 'TUN_IF=utun1024\nEXTRA_BLOCK_V6=2001:db8:abcd::/48\n' > "$TMP/tbl_v6.conf"
printf 'TUN_IF=utun1024\nALLOW_TAILNET=0\n' > "$TMP/tbl_local.conf"
printf 'TUN_IF=utun1024\n' > "$TMP/tbl_base.conf"
for v in base v4 v6 local; do
    "$KS_BIN" render-anchor --template "$TMPL" --config "$TMP/tbl_${v}.conf" --output "$TMP/tbl_${v}.pf"
done
if FAKE_PF_DIR="$TMP/pf" /bin/bash -c '
    set -euo pipefail
    T="$1"
    source "$T/ks_lib.sh"
    PFCTL="$T/fake_pf_kernel"; RUN_DIR="$T/pf"; LOG_DIR="$T/pf"; DAEMON_LOG="$T/pf/daemon.log"
    CONFIG_FILE="$T/pf/none.conf"; ANCHOR_FILE="$T/pf/anchor.pf"; DISABLED_FILE="$T/pf/disabled"
    TOKEN_FILE="$T/pf/token"; ARMED_FILE="$T/pf/armed"; STATS_FILE="$T/pf/stats"
    ensure_pflog0() { :; }
    echo 42 > "$TOKEN_FILE"
    loads() { /usr/bin/grep -c load "$T/pf/loads" || true; }
    fail() { echo "    $*" >&2; exit 1; }
    /bin/cp "$T/tbl_base.pf" "$ANCHOR_FILE"
    base_rules="$(expected_normalized_rules)"
    arm_locked >/dev/null
    [[ "$(loads)" == 1 ]] || fail "initial arm: expected 1 load, got $(loads)"
    n=1
    for v in v4 v6 local base; do
        /bin/cp "$T/tbl_${v}.pf" "$ANCHOR_FILE"
        [[ "$(expected_normalized_rules)" == "$base_rules" ]] || fail "$v: fixture changed rule text"
        arm_locked >/dev/null
        n=$((n + 1))
        [[ "$(loads)" == "$n" ]] || fail "$v: table-only change did not trigger a reload"
        arm_locked >/dev/null
        [[ "$(loads)" == "$n" ]] || fail "$v: unchanged tables triggered a spurious reload"
        [[ -f "$ARMED_FILE" ]] || fail "$v: not armed after reload"
    done
' _ "$TMP"; then
    ok "Table-only changes trigger exactly one reload; unchanged tables stay on the fast path"
else
    bad "Table-only change reload regression"
fi

echo "=== 5. Read-Only CLI, claude-gate & Example Artifact Checks ==="
if "$KS_BIN" --help >/dev/null \
    && ver_out="$("$KS_BIN" version)" \
    && /usr/bin/grep -q '^claude-killswitch v' <<< "$ver_out"; then
    ok "claude-killswitch --help and version"
else
    bad "claude-killswitch --help or version failed"
fi

if "$KS_BIN" detect >/dev/null; then
    ok "claude-killswitch detect runs without sudo"
else
    bad "claude-killswitch detect failed"
fi

# Non-root audit exercises all 4 sections including embedded Python Mihomo/socket scripts
if audit_out="$("$KS_BIN" audit 2>&1)" \
    && /usr/bin/grep -q '=== 4\. System DNS & Resolver Check ===' <<< "$audit_out"; then
    ok "claude-killswitch audit completes all 4 sections without sudo"
else
    bad "claude-killswitch audit failed or aborted early"
fi

# Verify render-anchor rejects missing option values cleanly
if "$KS_BIN" render-anchor --template >/dev/null 2>&1; then
    bad "render-anchor accepted missing --template value"
else
    ok "render-anchor rejects missing option value cleanly"
fi

if "$GATE_BIN" --help >/dev/null; then
    ok "claude-gate --help"
else
    bad "claude-gate --help failed"
fi

if CLAUDE_GATE_MAX_AGE=notanumber "$GATE_BIN" check >/dev/null 2>&1; then
    bad "claude-gate accepted non-integer CLAUDE_GATE_MAX_AGE"
else
    ok "claude-gate rejects invalid CLAUDE_GATE_MAX_AGE"
fi

if CLAUDE_GATE_WAIT_SECS=bad "$GATE_BIN" check >/dev/null 2>&1; then
    bad "claude-gate accepted non-integer CLAUDE_GATE_WAIT_SECS"
else
    ok "claude-gate rejects invalid CLAUDE_GATE_WAIT_SECS"
fi

if /usr/bin/python3 -m json.tool "${ROOT_DIR}/examples/sing-box-server-guard.json" >/dev/null 2>&1; then
    ok "examples/sing-box-server-guard.json valid JSON"
else
    bad "examples/sing-box-server-guard.json invalid JSON"
fi

if command -v node >/dev/null 2>&1; then
    if node --check "${ROOT_DIR}/examples/clash-override.js" >/dev/null 2>&1; then
        ok "examples/clash-override.js valid JS syntax"
    else
        bad "examples/clash-override.js invalid JS syntax"
    fi
else
    echo "  [INFO] node not installed; skipped JS syntax check"
fi

echo "=== 6. Installer & Uninstaller Help Flags ==="
if "${ROOT_DIR}/install.sh" --help >/dev/null && "${ROOT_DIR}/uninstall.sh" --help >/dev/null; then
    ok "install.sh --help and uninstall.sh --help"
else
    bad "install.sh or uninstall.sh --help failed"
fi

echo ""
echo "Summary: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
