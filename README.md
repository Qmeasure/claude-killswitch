# claude-killswitch

[![CI (macOS)](https://github.com/Qmeasure/claude-killswitch/actions/workflows/ci.yml/badge.svg)](https://github.com/Qmeasure/claude-killswitch/actions/workflows/ci.yml)
[![Platform: macOS](https://img.shields.io/badge/platform-macOS%2013%2B-black.svg)](#requirements--compatibility)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**English** | [简体中文](README.zh-CN.md)

An independent, kernel-level macOS Packet Filter (PF) kill switch that prevents Claude Desktop, Claude Code CLI, and background helper processes from leaking your real IP whenever your proxy client restarts, crashes, drops its TUN interface, or races at system boot.

---

## Why This Exists

Proxy routing rules only protect you **while the proxy process and its TUN interface are alive**. The moment your proxy app restarts, upgrades, crashes, or lags behind user login at boot, macOS falls back to your physical NIC (`en0` / `en1`) and background Claude helpers immediately connect directly to Anthropic (`160.79.104.0/21`, `2607:6bc0::/32`), Statsig telemetry (`34.128.128.0/24`), and local DNS resolvers.

`claude-killswitch` enforces fail-closed protection **below the proxy client**, directly inside the macOS XNU kernel:

```text
                    ┌──────────────────────────────────────────┐
                    │   Claude Desktop / Claude CLI / Apps     │
                    │           (uid >= 1, non-root)           │
                    └───────────┬──────────────────┬───────────┘
                                │                  │
                    Proxy UP    │                  │ Proxy DOWN / Crash /
                    (via TUN)   ▼                  │ Direct NIC / Boot Race
                    ┌───────────────────┐          ▼
                    │  Pinned Proxy TUN │  ┌──────────────────────────────┐
                    │  (e.g. utun1024)  │  │  XNU PF Pure-Deny Sub-Anchor │
                    │  Root proxy core  │  │  com.apple/050.ClaudeKillSwitch
                    │     (uid = 0)     │  │  • Zero `pass` / zero state  │
                    └─────────┬─────────┘  │  • Unconditional Anthropic   │
                              │            │    & Statsig drop (incl root)│
                              ▼            │  • Non-root DNS/DoT/QUIC/TCP │
                    Residential Proxy      │    blocked on `! $tun_if`    │
                    (encrypted tunnel)     └──────────────┬───────────────┘
                                                          ▼
                                                 BLOCKED IN KERNEL
                                              (off-TUN TCP/UDP denied)
```

> **Whole-Machine Scope Notice**: Rule 4 blocks **all non-root public TCP/UDP traffic** that bypasses your pinned proxy TUN, not only Claude. Plan for three operational side effects:
> 1. **Captive-portal Wi-Fi login** (hotels/airports): pause temporarily with `sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch off`, complete sign-in, then re-enable with `on`.
> 2. **LAN router system DNS**: macOS `mDNSResponder` runs as non-root (`_mdnsresponder`), so Rule 3 blocks DNS queries to your LAN router (`:53`) unless your TUN proxy intercepts/overrides DNS.
> 3. **Other VPNs & iCloud Private Relay**: traffic bypassing your pinned TUN interface (including secondary VPNs, iCloud Private Relay, or user-space proxies) is blocked by Rule 4. Tailscale peer ranges (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`) are permitted by default (`ALLOW_TAILNET=1`).

---

## Key Features

- **Zero modification to `/etc/pf.conf`**: Loads exclusively into a dedicated sub-anchor (`com.apple/050.ClaudeKillSwitch`) under Apple's built-in `anchor "com.apple/*"`. AirDrop, Application Firewall, and macOS system rules remain untouched.
- **Pure-deny, zero-state ruleset**: Contains **zero `pass` rules** and creates **zero floating PF states**, eliminating stale-state leaks across interface transitions.
- **Safe XNU `user >= 1` filtering (no `UID_MAX` proxy self-DOS)**: Uses `user >= 1` (`PF_OP_GE`) instead of the common `user != 0` (`PF_OP_NE`) antipattern so XNU's unattributed-socket sentinel (`UID_MAX = 2147483647`) never triggers spurious TCP RSTs against your `root`-owned proxy core. See [Why `user >= 1` instead of `user != 0`](#why-user--1-instead-of-user--0).
- **Unconditional Anthropic & Statsig hard block**: Rule 1 carries **no `user` clause** and drops off-TUN traffic to Anthropic-owned ranges (`160.79.104.0/21`, `153.61.208.0/20`, `153.61.224.0/22`, `2607:6bc0::/32`), Statsig (`34.128.128.0/24`), and 6to4 (`proto 41`) even for `root` and `UID_MAX`.
- **Covers DNS, DoT, DoH, QUIC, IPv6 & IP fragments**: Blocks off-TUN TCP/UDP `53` & `853` (including LAN router `:53` and Tailscale `100.100.100.100:53`), off-TUN UDP/443 (QUIC), TCP/443 (DoH), IPv6, and unreassembled IP fragments.
- **Root-safe install location & automatic offline-lockout rollback**: Installs into `/Library/PrivilegedHelperTools/claude-killswitch/` (root-owned on both Apple Silicon and Intel Homebrew Macs), validates ancestor directory ownership, and automatically disarms (`off`) if post-arm connectivity breaks due to a non-root proxy core or wrong TUN interface.
- **Self-healing 10-second `LaunchDaemon` watchdog**: Arms automatically at boot, continuously verifies live kernel rules/tables/tokens, rotates `daemon.log` automatically, and releases only its own PF reference token (`pfctl -X`) on `off` or uninstall.
- **Zero-downtime verification (`test`)**: Proves every deny rule works **without stopping your proxy**, using `IP_BOUND_IF` / `/usr/bin/dig` probes bound to your physical NIC and verified packet-by-packet against `pflog0` (exact anchor, sub-rule index, protocol, and ephemeral source port).
- **Boot-gate launcher (`claude-gate`)**: Optional wrapper that refuses to start Claude Desktop or Claude Code CLI unless the root-owned armed marker is fresh and the pinned TUN interface is `UP,RUNNING`.
- **Read-only status export for dashboards**: Every watchdog cycle writes `/var/run/claude-killswitch.stats` (`0644`) with kernel verification results and per-rule PF hit counters, so a non-root monitor can visualize the kill switch without `sudo`. See [Status Export for Dashboards](#status-export-for-dashboards).

---

## Requirements & Compatibility

- **macOS 13+** (live-verified on macOS 15+, Apple Silicon & Intel).
- **Xcode Command Line Tools** (`xcode-select --install`) for macOS `/usr/bin/python3`.
- **A TUN-mode proxy whose forwarding core runs as `root` (`uid=0`)** with a **pinned TUN interface name** (for example, `device: utun1024` in Mihomo/Clash).

| Proxy Client | Status | Notes |
| --- | :---: | --- |
| Clash Verge Rev (Service Mode + TUN) | Verified | Auto-detected by `detect`, `audit`, and `test` |
| Clash Party / Mihomo Party (TUN Service) | Verified | Auto-detected by `detect`, `audit`, and `test` |
| ClashX Meta / Mihomo CLI (`sudo`) / `sing-box` (`sudo`) | Supported | Requires `uid=0` forwarding core; set `MIHOMO_API` if using selector checks |
| Surge / Stash Mac / App Store Network Extensions | Unverified | **Only compatible if the forwarding core runs as `uid=0`.** User-level engines are blocked by Rule 4 (installer auto-rolls back if post-arm probe fails) |
| Non-root user-space / HTTP-only proxy (no TUN) | Not supported | PF requires a pinned TUN interface and `uid=0` forwarding core |

> **Pin your TUN device name**: Explicitly set a static TUN device name in your proxy client (e.g., `device: utun1024` in Mihomo/Clash) so macOS does not assign a different `utun` index after a reboot.

---

## Quick Start

### 1. Clone and inspect your Mac's network environment (no `sudo` required)

```bash
git clone https://github.com/Qmeasure/claude-killswitch.git
cd claude-killswitch
./bin/claude-killswitch detect
```

`detect` lists active `utun*` interfaces, highlights Fake-IP (`198.18.x.x`) proxy TUN candidates, verifies whether your proxy core runs as `uid=0` (`root`), and prints the recommended install command.

### 2. Install and arm

```bash
# Option A: Pass your pinned TUN interface explicitly (recommended)
sudo ./install.sh --tun-if utun1024

# Option B: Auto-detect when exactly one 198.18.x.x Fake-IP TUN is active
sudo ./install.sh --auto

# Optional: Exclude Tailscale ranges (100.64.0.0/10, fd7a:115c:a1e0::/48)
sudo ./install.sh --tun-if utun1024 --no-tailnet
```

The installer runs preflight checks, validates the rendered PF anchor (`pfctl -nf`) and plist (`plutil -lint`), installs binaries under `/Library/PrivilegedHelperTools/claude-killswitch/` (creating convenience symlinks in `/usr/local/{sbin,bin}` only if those directories are strictly root-owned), confirms live kernel verification, and automatically runs `off` if post-arm connectivity drops unexpectedly.

### 3. Run zero-downtime live verification

```bash
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch test
```

Your proxy stays running throughout the entire test. All negative probes bind directly to your physical NIC via `IP_BOUND_IF` and require three simultaneous proofs: expected socket error, exact PF sub-rule packet counter increment, and exact packet-level match in `pflog0`.

### 4. (Optional) Configure residential verification & boot-gate

Edit `/etc/claude-killswitch.conf` (`0600 root:wheel`) to enable Mihomo residential allowlist verification, forbidden datacenter IP checks, or extra blocked CIDRs, then reload cleanly:

```bash
sudo nano /etc/claude-killswitch.conf
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch reload
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch test --check-anthropic
```

To prevent boot-order races:
1. Remove **Claude.app** from **System Settings -> General -> Login Items**.
2. Launch Claude Desktop via `/Library/PrivilegedHelperTools/claude-killswitch/claude-gate desktop`, or alias Claude Code CLI:
   ```bash
   alias claude='/Library/PrivilegedHelperTools/claude-killswitch/claude-gate cli'
   ```

---

## Command Reference

All root commands use the canonical path `/Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch` (when `/usr/local/sbin` is root-owned, `/usr/local/sbin/claude-killswitch` is also symlinked; note `/usr/local/sbin` is not in default macOS `$PATH`).

| Subcommand | Privilege | Purpose |
| --- | :---: | --- |
| `detect` | User | Inspect active `utun*`, physical NIC, router, and proxy core UID |
| `audit` | User / `sudo` | Read-only 4-dimension audit (run with `sudo` to also read `0600` config & verify live PF state) |
| `status` | `sudo` | Show pause state, PF status, live anchor rules, hit counters, and TUN |
| `verify` | `sudo` | Exit `0` iff Kill Switch is armed and matches live kernel PF state |
| `test [phys_if] [--check-anthropic]` | `sudo` | Run zero-downtime `IP_BOUND_IF` + `pflog0` verification suite |
| `reload` | `sudo` | Validate `/etc/claude-killswitch.conf`, re-render PF anchor, and re-arm |
| `off` | `sudo` | Persistently pause, flush sub-anchor, and release PF reference token |
| `on` | `sudo` | Clear administrative pause and arm immediately |
| `claude-gate {desktop\|cli\|check}` | User | Fail-closed launcher verifying root armed marker + `UP,RUNNING` TUN |

---

## Configuration (`/etc/claude-killswitch.conf`)

Installed as **`0600 root:wheel`** (preserved across upgrades unless `--force-config` is passed with `--tun-if`/`--auto`/`--config`) and parsed strictly as `KEY=VALUE` pairs—never executed via shell `source`, and duplicate keys are rejected. Full annotated template: [`config/claude-killswitch.conf.example`](config/claude-killswitch.conf.example).

| Key | Default | Description |
| --- | --- | --- |
| `TUN_IF` | *(required)* | Pinned proxy TUN interface (`^utun[0-9]+$`) |
| `ALLOW_TAILNET` | `1` | Include Tailscale peer ranges (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`) in local tables (`0` = LAN only) |
| `EXTRA_BLOCK_V4` / `EXTRA_BLOCK_V6` | *(empty)* | Extra comma-separated CIDRs added to unconditional Rule 1 |
| `FAIL_CLOSED_KILL` | `0` | Set to `1` to terminate local Claude processes if PF verification fails |
| `CLAUDE_GROUP` | *(empty)* | Mihomo/Clash selector group name to audit and verify |
| `ALLOWED_CLAUDE_NODES` | *(empty)* | Comma-separated residential node allowlist enforced by `test` |
| `FORBIDDEN_EGRESS_IPS` | *(empty)* | Datacenter/VPS IPs that must never appear as Claude's exit IP |
| `PROXY_SERVER_IPS` | *(empty)* | Upstream proxy IPs explicitly checked for 0 `pflog0` misfires |
| `EXPECTED_CLAUDE_LOC` | *(empty)* | Expected 2-letter ISO country code in Anthropic trace (e.g. `US`) |
| `VERIFY_ANTHROPIC_TRACE` | `auto` | `auto` (only when residential lock verified or `--check-anthropic`), `always`, or `never` |
| `MIHOMO_API` / `MIHOMO_SECRET` | *(auto)* | Optional unix socket path or loopback HTTP controller (`http://127.0.0.1:<port>`); secret passed via stdin pipe |
| `PROXY_TEST_URL` | `https://1.1.1.1/cdn-cgi/trace` | Endpoint used for general proxy connectivity check |
| `DIRECT_TEST_URL` | `https://www.apple.com/library/test/success.html` | Endpoint used for 10-way concurrent connectivity test |

---

## Why `user >= 1` Instead of `user != 0`

Most macOS PF kill switch guides write `block ... user != 0` hoping to allow `root` (`uid=0`) proxy traffic while blocking regular users. On modern macOS / XNU kernels, **`user != 0` causes intermittent `connect: connection refused` and `broken pipe` errors on your `root` proxy core**.

In Apple XNU's `bsd/net/pf.c`, when `pf_socket_lookup()` cannot attribute an outbound packet to an active socket (common on post-`close()` TCP `FIN` retransmits and concurrent PCB hash contention), XNU assigns the sentinel value `UID_MAX` (`2147483647`). XNU's `pf_match_uid()` explicitly handles `UID_MAX`:

```c
if (u == UID_MAX && op != PF_OP_EQ && op != PF_OP_NE) {
    return 0;
}
```

| Socket UID | `user != 0` (`PF_OP_NE`) | `user >= 1` (`PF_OP_GE`) | Effect |
| --- | :---: | :---: | --- |
| `0` (`root` proxy core) | Allowed | Allowed | Proxy egress passes normally |
| `2147483647` (`UID_MAX` unknown) | **Blocked (bug)** | **Allowed** | Eliminates spurious RSTs against proxy core |
| `1..65535` (users & non-root daemons) | Blocked | Blocked | Blocks Claude, browsers, and helpers off-TUN |
| `4294967294` (`nobody` / `-2`) | Blocked | Blocked | Unsigned comparison still satisfies `>= 1` |

**Explicit tradeoff**: Rules 3–4 skip `UID_MAX` packets, so **Rule 1 intentionally carries no `user` clause** and unconditionally drops all off-TUN traffic to Anthropic AS399358 and Statsig CIDRs—even for `root` and `UID_MAX`. See [`docs/architecture.md`](docs/architecture.md) for the complete technical analysis and scope boundaries.

---

## Status Export for Dashboards

Reading PF hit counters normally requires root (`/dev/pf`). To let a local, unprivileged dashboard show what the kill switch is doing, the watchdog rewrites `/var/run/claude-killswitch.stats` atomically on every `arm` cycle (every 10 seconds), on fail-closed, and on `off`. The file is `root`-owned and world-readable (`0644`); it contains no secrets.

```text
# claude-killswitch stats v1
version=1.1.0
updated_epoch=1797830219
verified=1              # 1 = live kernel state matched the anchor file this cycle
reason=                 # fail-closed reason, or "paused" after `off`
pf_enabled=1
parent_attached=1       # anchor "com.apple/*" present in the main ruleset
token_held=1            # our own PF enable reference token is active
tun_if=utun1024
--- rules ---
<raw output of: pfctl -a com.apple/050.ClaudeKillSwitch -vsr>
```

Everything after `--- rules ---` is the unmodified `pfctl -vsr` output: each `block ...` line is followed by a `[ Evaluations: ... Packets: ... Bytes: ... States: ... ]` counter line. Counters are cumulative since the anchor was last loaded and reset when it is reloaded. Rules can be grouped by their text: `<anthropic_v4>`, `<anthropic_v6>` or `proto ipv6` (Rule 1), `fragment` (Rule 2), ports `53` / `853` (Rule 3), and `<local_v4>` / `<local_v6>` (Rule 4 catch-all). Any packet counted by Rule 1 means a process tried to reach Anthropic or Statsig off-TUN and was dropped.

`/Library/Logs/claude-killswitch/daemon.log` records only state changes (anchor loads, fail-closed events, pauses), so it doubles as an event timeline.

---

## Defense-in-Depth Companions

A local PF kill switch stops **off-TUN leaks** (proxy crashes, restarts, boot races). For complete residential isolation, pair it with:

1. **Client-side residential allowlist**: [`examples/clash-override.js`](examples/clash-override.js) strips non-residential nodes from your Claude selector and fails closed to `["REJECT"]` if residential nodes disappear.
2. **Server-side hard reject**: [`examples/sing-box-server-guard.json`](examples/sing-box-server-guard.json) rejects Anthropic domains and AS399358 CIDRs on all datacenter inbounds so misrouted client traffic can never egress from a VPS IP.

---

## Emergency Disable & Clean Uninstall

```bash
# Temporarily pause (flushes ONLY com.apple/050.ClaudeKillSwitch and releases our PF token)
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch off

# Re-enable
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch on

# Uninstall cleanly (preserves /etc/claude-killswitch.conf and logs)
sudo ./uninstall.sh

# Full uninstall including config and logs
sudo ./uninstall.sh --purge
```

---

## Documentation & Security

- [Architecture & XNU PF Deep Dive](docs/architecture.md)
- [Security Policy & Threat Model](SECURITY.md)
- [Contributing & Local Static Tests](CONTRIBUTING.md)
- [Changelog](CHANGELOG.md)

## License

[MIT](LICENSE)
