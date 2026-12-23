# Architecture & XNU PF Technical Reference

This document explains how `claude-killswitch` integrates with macOS XNU Packet Filter (PF), why each design choice exists, and what tradeoffs apply.

---

## 1. Anchor Placement Without Touching `/etc/pf.conf`

macOS loads `/etc/pf.conf` at boot, which includes a wildcard anchor near the top of the main ruleset:

```pf
anchor "com.apple/*"
```

Apple's built-in subsystems load their sub-anchors under `com.apple/` in lexicographical order (for example, `200.AirDrop` and `250.ApplicationFirewall`).

`claude-killswitch` loads its rules exclusively into:

```text
com.apple/050.ClaudeKillSwitch
```

Why this placement matters:
- **Never modifies `/etc/pf.conf`**: macOS updates and System Integrity Protection (SIP) assumptions stay intact.
- **Evaluated early (`050.*`)**: Runs before later Apple anchors.
- **Zero interference with siblings**: Because the sub-anchor contains **only `block ... quick` rules and zero `pass` rules**, any non-blocked packet simply falls through to subsequent Apple anchors (`AirDrop`, `ApplicationFirewall`, etc.).
- **Fail-closed parent check**: Before arming, `claude-killswitch` verifies `pfctl -sr` contains `^anchor "com\.apple/\*"` (anchored at line start so `scrub-anchor "com.apple/*"` cannot false-match). It never blindly executes `pfctl -f /etc/pf.conf`, which could flush existing system rules.

---

## 2. Pure-Deny, Zero-State Design

Standard PF firewalls use `pass ... keep state`, which inserts entries into PF's state table. Under macOS PF's default floating state policy, an already-established TCP or UDP state created during a brief TUN outage can survive interface transitions and continue bypassing rules.

`claude-killswitch` eliminates this class of bug by design:
1. **Zero `pass` rules**: The anchor never creates PF states of its own (`verify_live_kernel_state` actively rejects any ruleset containing `^pass `).
2. **`quick` on every rule**: Once a packet matches a deny rule, evaluation terminates immediately; later anchors cannot override it.
3. **Explicit state scrubbing on arm**: Whenever `arm` loads or reloads the sub-anchor, `scrub_anthropic_states` iterates every CIDR currently in `<anthropic_v4>` and `<anthropic_v6>` and executes `pfctl -k` to kill any pre-existing states toward those prefixes.

---

## 3. Rule Ordering & Semantics

The compiled anchor evaluates 4 logical groups (19 expanded kernel rules):

1. **Unconditional Anthropic / Statsig / 6to4 deny (no `user` clause)**:
   - `block drop out log quick on ! $tun_if inet from any to <anthropic_v4>`
   - `block drop out log quick on ! $tun_if inet6 from any to <anthropic_v6>`
   - `block drop out log quick on ! $tun_if inet proto 41`
   - Covers Anthropic-owned ranges (`160.79.104.0/21`, `153.61.208.0/20`, `153.61.224.0/22`, `2607:6bc0::/32`), Statsig (`34.128.128.0/24`), any user-configured `EXTRA_BLOCK_V4`/`EXTRA_BLOCK_V6`, and IPv6-in-IPv4 (6to4) encapsulation.
   - Note on IPv6 prefix length: Anthropic AS399358 announces multiple `/48` sub-prefixes under `2607:6bc0::/32` (such as `2607:6bc0:11::/48`); blocking the full `/32` prevents silent leaks on newer prefixes.
2. **Off-TUN IP fragment deny**:
   - XNU's `pf_test_fragment()` skips Layer-4 port checks on unreassembled fragments. Blocking off-TUN non-loopback TCP/UDP fragments prevents port-53/853 bypass via fragmentation.
3. **Non-root off-TUN DNS / DoT / DoQ deny (`user >= 1`)**:
   - Blocks TCP and UDP ports `53` and `853` toward `! 127.0.0.0/8` and `! ::1/128`.
   - Deliberately placed **before** the `<local_v4>` catch-all so plaintext DNS queries to a LAN router (`192.168.x.1:53`) or Tailscale MagicDNS (`100.100.100.100:53`) are blocked off-TUN.
4. **Non-root off-TUN public TCP & UDP catch-all (`user >= 1`)**:
   - Uses `block return` toward `! <local_v4>` and `! <local_v6>`.
   - Covers public HTTPS (including DoH on TCP/443), QUIC (UDP/443), and third-party telemetry (Cloudflare, Sentry, Datadog, Intercom).
   - `block return` causes the kernel to return `ECONNREFUSED` / ICMP unreachable locally so applications fail fast instead of hanging on timeouts—without forwarding off-TUN TCP/UDP packets onto physical NICs.

---

## 4. XNU `pf_match_uid()` and the `UID_MAX = 2147483647` Trap

When an outbound packet passes through PF on macOS, XNU calls `pf_socket_lookup()` to resolve the owning process's UID. If the socket is already closed (for example, a `FIN` retransmit after `close()`) or momentarily unavailable due to concurrent PCB hash contention, XNU sets the packet's UID to `UID_MAX` (`2147483647` in `<sys/syslimits.h>`).

In Apple's XNU `bsd/net/pf.c`, `pf_match_uid()` checks:

```c
if (u == UID_MAX && op != PF_OP_EQ && op != PF_OP_NE) {
    return 0;
}
```

- With **`user != 0`** (`PF_OP_NE`), the guard is bypassed: `UID_MAX != 0` evaluates to **true**, causing PF to match `block return` against packets originating from a `root`-owned proxy core (`uid=0`), injecting spurious local TCP RSTs (`connect: connection refused` / `broken pipe`) into live proxy sessions.
- With **`user >= 1`** (`PF_OP_GE`), the guard returns `0` (no match) for `UID_MAX`, skips `uid=0` (`0 >= 1` is false), and blocks every real non-root UID from `1` through `4294967294` (including interactive users `501+`, non-root system daemons, and `nobody` = `-2` unsigned = `4294967294`).

### Explicit Tradeoff

Because Rules 3–4 use `user >= 1`, an unattributed (`UID_MAX`) packet from a non-root process toward a non-Anthropic, non-Statsig third-party host would skip Rules 3–4. Rule 1 therefore has **no `user` clause** and enforces an unconditional kernel drop for Anthropic and Statsig CIDRs regardless of UID attribution.

---

## 5. PF Reference Tokens (`pfctl -E` / `pfctl -X`)

macOS PF maintains an in-kernel reference counter so multiple subsystems can enable PF independently without turning it off under each other.

- `claude-killswitch arm` acquires exactly one decimal reference token via `pfctl -E` and stores it atomically (`0600`) in `/var/run/claude-killswitch.token`.
- `claude-killswitch off` and `uninstall.sh` release **only that token** via `pfctl -X <token>`, after verifying the token is still active in `pfctl -s References` (using forced string comparison in `awk` to preserve full 64-bit token precision).
- `pfctl -d` is **never called**.

---

## 6. Zero-Downtime Verification (`IP_BOUND_IF` + `pflog0`)

Testing a kill switch by shutting down your proxy exposes any running Claude process to a real leak window if anything is misconfigured.

`claude-killswitch test` avoids that risk completely:
1. Leaves your proxy running for the entire test and uses a dedicated test lock (`/var/run/claude-killswitch-test.lock`) so the 10-second `LaunchDaemon` watchdog continues refreshing `/var/run/claude-killswitch.armed` without interruption.
2. Starts `tcpdump -nn -e -q -l --immediate-mode -s 256 -i pflog0`.
3. Executes negative probes bound directly to the physical interface via Darwin socket option `IP_BOUND_IF` (`25`, or `IPV6_BOUND_IF` `125`), binding an explicit ephemeral source port (`SRC_PORT=<port>`).
4. For LAN router UDP/53 probes, invokes Apple platform-signed `/usr/bin/dig -b <phys_ip>#<port>` with `HOME=/nonexistent` so macOS Local Network TCC privacy prompts do not pre-empt PF before the packet reaches XNU.
5. Requires **all three conditions** for every negative probe:
   - Exact expected exit status (`10` for Python probes, `9` for `dig` timeout—distinct from `0` leak or `20` setup error);
   - Exact PF sub-rule packet counter delta `> 0`;
   - Exact line in `pflog0` matching the truncated 15-character sub-anchor name (`050.ClaudeKillS`, per XNU's `PFLOG_RULESET_NAME_SIZE - 1`), sub-rule index, physical interface, ephemeral source port, destination IP/port, and protocol tag.
6. Only runs the `root` Anthropic CIDR probe (Phase 2) if every harmless Phase 1 probe succeeded, and only runs live Anthropic egress verification (Phase 3) if explicitly enabled or after Mihomo allowlist verification passes.
7. Gracefully stops `tcpdump` with `SIGINT` and asserts `0 packets dropped by kernel` plus zero `pflog0` misfires against observed upstream proxy server peers during live concurrent traffic.

---

## 7. Threat Model & Non-Goals

### Protected Against
- Proxy client restart, crash, hang, or silent TUN teardown
- macOS boot-order races before proxy TUN initialization
- DNS, DoT, DoH, QUIC, IPv6, 6to4, and IP-fragment leaks off-TUN
- Misconfigured LAN router DNS or Tailscale MagicDNS (`100.100.100.100:53`) hijacking queries off-TUN
- **Local privilege-safe installation & config handling**: binaries and templates live in `/Library/PrivilegedHelperTools/claude-killswitch` (verified root-owned ancestor chain even on Intel Homebrew Macs), `/etc/claude-killswitch.conf` is `0600 root:wheel` parsed without shell `source`, `MIHOMO_SECRET` travels strictly over an in-memory `stdin` pipe, and auto-discovered unix sockets are verified via `lstat` ownership and permission checks.

### Not Covered by Local PF Alone
- **Misrouting *inside* the proxy**: If your proxy TUN is up, PF intentionally passes TUN traffic to your proxy core. Preventing your proxy from routing Claude to a datacenter IP or `DIRECT` requires client-side allowlisting (`examples/clash-override.js`) and server-side rejection (`examples/sing-box-server-guard.json`).
- **Whole-machine non-root TCP/UDP caveats**: Captive-portal Wi-Fi login, LAN router DNS via `mDNSResponder`, secondary VPNs, iCloud Private Relay, and non-root proxy cores are blocked off-TUN by Rules 3–4.
- **Non-Anthropic ICMP, `root` egress, and boot/watchdog windows**: Non-Anthropic ICMP is outside Rule 4's `proto { tcp, udp }` scope; `uid=0` processes are allowed off-TUN for non-Anthropic destinations; early boot before macOS loads `/etc/pf.conf` and the 10-second `StartInterval` re-arm cadence are inherent OS timing boundaries.
- **Local `root` compromise**: A malicious `root` process can modify PF rules directly.
- **Non-Anthropic third-party SaaS telemetry on dynamic CDN IPs**: Covered by Rule 4 for normal non-root sockets, and by proxy routing when TUN is up, but not listed in Rule 1's static IP tables unless added via `EXTRA_BLOCK_V4`/`EXTRA_BLOCK_V6`.
