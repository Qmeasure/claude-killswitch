# Security Policy

## Supported Versions

| Version | Supported |
| --- | :---: |
| `1.x` | Yes |

## Security Model & Privilege Boundaries

`claude-killswitch` installs a `root`-owned macOS `LaunchDaemon` (`local.claude-killswitch`) under `/Library/PrivilegedHelperTools/claude-killswitch/` and manages a dedicated XNU PF sub-anchor (`com.apple/050.ClaudeKillSwitch`). Because it runs with `root` privileges, the codebase enforces the following invariants:

1. **No shell execution of config files**: `/etc/claude-killswitch.conf` is parsed line-by-line as strict `KEY=VALUE` pairs, rejects duplicate or unknown keys, and validates values with regex and Python `ipaddress` parsers. It is never passed to `source` or `eval`.
2. **Root ownership & permission checks**: Every `root`-privileged config load checks that `/etc/claude-killswitch.conf` is a regular file owned by `uid=0` and not group/world-writable (and additionally requires `0400`/`0600` whenever `MIHOMO_SECRET` is set). Mutating/verification commands (`reload`, `test`) abort immediately on any validation error; watchdog and diagnostic commands (`arm`, `on`, `status`, `sudo audit`) log a warning and continue using the already-installed PF anchor and safe defaults so an un-reloaded edit typo cannot disable kernel protection.
3. **Root-owned install chain & symlink refusal**: `install.sh` verifies every existing ancestor directory of `/Library/PrivilegedHelperTools/claude-killswitch`, `/etc/claude-killswitch.conf`, `/etc/pf.anchors/local.claude-killswitch`, `/Library/LaunchDaemons/local.claude-killswitch.plist`, and `/Library/Logs/claude-killswitch` is root-owned, non-writable by non-root, and not a symlink. Optional `/usr/local/{sbin,bin}` symlinks are skipped on systems (such as Intel Homebrew Macs) where `/usr/local` is user-owned. `reload` refuses symlinks on all managed runtime paths.
4. **Scoped PF impact**: Only `com.apple/050.ClaudeKillSwitch` is loaded or flushed, parent attachment strictly matches `^anchor "com\.apple/\*"` (never `scrub-anchor`), and only our own PF reference token (`pfctl -E` / `pfctl -X`, compared as a string) is acquired or released. `/etc/pf.conf` is never modified or reloaded blindly.
5. **Secret hygiene & socket trust**: `/etc/claude-killswitch.conf` is installed and preserved across upgrades as `0600 root:wheel`. `MIHOMO_SECRET` is passed to Python controller probes exclusively over an in-memory `stdin` pipe (never on `argv`, environment variables, or temporary files). Auto-discovered unix sockets (`/var/run/clash-verge-service/...` and `/tmp/mihomo-party-<uid>-*.sock`) are verified with `lstat` (`S_ISSOCK`, owned by `uid=0` or the target user, not group/world-writable) before connecting.
6. **Fail-closed defaults**: Missing anchor files, syntax errors, or missing parent `anchor "com.apple/*"` immediately remove `/var/run/claude-killswitch.armed` and log `FAIL-CLOSED`.

## Known Scope Boundaries

- **Whole-machine non-root TCP/UDP scope**: Rule 4 denies all non-root public TCP/UDP off-TUN (not only Claude). Captive-portal login, LAN router DNS via `mDNSResponder`, secondary VPNs, and non-root proxies are blocked off-TUN.
- **Traffic outside Rules 1–4**:
  - Non-Anthropic, non-Statsig ICMP or non-TCP/UDP protocols off-TUN are not blocked by Rule 4 (Rule 1 blocks all IP protocols toward `<anthropic_v4>` / `<anthropic_v6>` plus IPv4 `proto 41`).
  - `root` (`uid=0`) processes are intentionally allowed off-TUN for non-Anthropic destinations so your proxy core can reach upstream servers.
  - There is an inherent early-boot window before macOS loads `/etc/pf.conf` and `launchd` starts `local.claude-killswitch`, as well as a 10-second `StartInterval` re-arm cadence if an external administrator manually flushes PF.
- **Proxy core trust**: `claude-killswitch` assumes your `root`-owned proxy core (`uid=0`) routes traffic correctly once it enters the pinned TUN interface. Always pair this tool with a strict residential allowlist in your proxy client (`examples/clash-override.js`) and server-side rejection on datacenter nodes (`examples/sing-box-server-guard.json`).
- **Anthropic IP updates**: Static CIDRs in `<anthropic_v4>` and `<anthropic_v6>` reflect Anthropic's AS399358 announcements and Statsig (`34.128.128.0/24`). Additional CIDRs can be added immediately via `EXTRA_BLOCK_V4` / `EXTRA_BLOCK_V6` in `/etc/claude-killswitch.conf` followed by `reload`.

## Reporting a Vulnerability

If you discover a PF bypass, privilege escalation vector, config-parsing flaw, or leak condition, please open a **GitHub Security Advisory** (private vulnerability report) on this repository rather than posting an exploit publicly. Include:

- macOS version (`sw_vers`) and architecture (`uname -m`)
- Output of `sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch status` (redact any personal hostnames or IPs)
- Minimal reproduction steps and expected vs. observed `pflog0` behavior
