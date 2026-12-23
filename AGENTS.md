# AGENTS.md — claude-killswitch

## Project Architecture

`claude-killswitch` is a standalone, general-purpose macOS XNU Packet Filter (PF) kill switch that prevents Claude Desktop, Claude Code CLI, and background processes from leaking direct physical-NIC traffic when a root-owned TUN proxy restarts, crashes, drops its TUN interface, or races at boot.

- `bin/claude-killswitch`: Main CLI controller installed to `/Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch`; provides 10-second `LaunchDaemon` watchdog (`arm`), safe config validator & anchor renderer (`render-anchor`, `reload`), live kernel check (`verify`), non-root environment detector (`detect`), read-only 4-dimension auditor (`audit`), and zero-downtime verifier (`test`).
- Status export: every `arm` outcome (fast path, full load, fail-closed, pause) and `off` calls `write_stats`, which atomically rewrites `/var/run/claude-killswitch.stats` (`0644`): a `key=value` header (`version`, `updated_epoch`, `verified`, `reason`, `pf_enabled`, `parent_attached`, `token_held`, `tun_if`) followed by `--- rules ---` and the raw `pfctl -a <anchor> -vsr` counters, so unprivileged dashboards can show per-rule hits. Its failures are ignored (`|| true`) and must never affect arming. Keep the v1 format backward compatible (add keys, never rename); `uninstall.sh` removes the file.
- `bin/claude-gate`: User-space fail-closed launcher (`desktop`, `cli`, `check`) installed to `/Library/PrivilegedHelperTools/claude-killswitch/claude-gate`; verifies `/var/run/claude-killswitch.armed` (root-owned, fresh) and the pinned TUN interface (`UP,RUNNING`) before starting Claude.
- `config/claude-killswitch.pf.conf.tmpl`: Pure-deny PF sub-anchor template rendered to `/etc/pf.anchors/local.claude-killswitch` and loaded exclusively into `com.apple/050.ClaudeKillSwitch`.
- `config/claude-killswitch.conf.example`: Annotated configuration reference installed as `0600 root:wheel` to `/etc/claude-killswitch.conf`.
- `config/local.claude-killswitch.plist.tmpl`: Root `LaunchDaemon` definition (`StartInterval=10`, `RunAtLoad=true`, `WatchPaths` on the PF anchor file).
- `install.sh` / `uninstall.sh`: Parameterized root installer (`--tun-if`, `--auto`, `--config`, `--no-tailnet`, `--force-config`, `--allow-offline`) with root-ownership chain verification and pre/post connectivity rollback, plus verified uninstaller (`--purge`).
- `examples/`: Reference defense-in-depth snippets (`clash-override.js`, `sing-box-server-guard.json`).
- `tests/test_static.sh`: Non-destructive static, template rendering (`pfctl -nf`), config-parser security, and CLI verification suite runnable without `sudo` and in GitHub Actions (`macos-latest`).
- `docs/architecture.md`, `SECURITY.md`, `CONTRIBUTING.md`, `README.md`, `README.zh-CN.md`: Technical and user documentation.

### Verification Commands

- Non-destructive local & CI checks (no root required, never touches live PF):
  ```bash
  ./tests/test_static.sh
  ```
- Live zero-downtime verification on an installed Mac (never stops the proxy):
  ```bash
  sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch test
  ```

## Known Pitfalls & Invariants

1. **macOS Bash 3.2 compatibility & `pipefail`**: `/bin/bash` on macOS is 3.2.57. Avoid Bash 4+ constructs (`declare -A`, `mapfile`, `${var,,}`, `${var: -1}`). Any variable accessed in an `EXIT` trap must be declared at global scope. Under `set -euo pipefail`, always guard `grep` commands that legitimately match 0 lines (such as checking an empty flushed PF anchor in `off`) with `|| true`.
2. **XNU `UID_MAX = 2147483647` sentinel**: Rules 3–4 MUST keep `user >= 1` (`PF_OP_GE`), never `user != 0` (`PF_OP_NE`), because XNU `pf_match_uid()` matches `UID_MAX` on `PF_OP_NE` and breaks `root`-owned proxy cores with spurious local TCP RSTs. Rule 1 MUST keep **no `user` clause** so Anthropic/Statsig CIDRs stay unconditionally blocked even for `root` and `UID_MAX`.
3. **Zero `pass` rules & zero `/etc/pf.conf` edits**: `verify_live_kernel_state` strictly rejects any `^pass ` rule and checks parent `^anchor "com\.apple/\*"`. Never call `pfctl -f /etc/pf.conf` or `pfctl -d`.
4. **XNU `pflog` 15-character truncation**: `pflog0` truncates sub-anchor names to 15 chars (`050.ClaudeKillS`). `SUB_ANCHOR_LOG_PREFIX` is derived from `ANCHOR_NAME` (`${SUB_ANCHOR:0:15}`); keep `ANCHOR_NAME` and `pflog0` pattern logic in sync.
5. **Root-owned paths & secret hygiene**: Runtime binaries live under `/Library/PrivilegedHelperTools/claude-killswitch/` (never trust user-owned `/usr/local` on Intel Homebrew Macs). `/etc/claude-killswitch.conf` is `0600 root:wheel`, never sourced, rejects duplicate keys, passes `MIHOMO_SECRET` only via `stdin` pipe, and verifies `lstat` ownership/mode on unix sockets before connecting.
6. **Public repository hygiene**: This is a public open-source project. Never commit personal usernames, hostnames, private IPs, ports, credentials, or machine-specific paths.
7. **Rule text does not reveal table contents**: `pfctl -sr` prints only `<table>` names, so `verify_live_kernel_state` must also compare table entries (`pfctl -nvf` vs `pfctl -T show`). `-T show` indents each entry with 3 spaces, lists them in kernel order, and prints single hosts without `/32` or `/128` (as `-nvf` does); strip whitespace and sort before comparing. A format mismatch here makes the watchdog fail closed every 10 seconds.

## How to Make Changes Safely

- **Changing PF rules**: Edit `config/claude-killswitch.pf.conf.tmpl` (never an installed anchor directly), update rule-matching needles in `bin/claude-killswitch` (`cmd_test`) if rule text changes, and run `./tests/test_static.sh` to verify `/sbin/pfctl -nf` across all template permutations.
- **Adding config keys**: Register the key in `config/claude-killswitch.conf.example`, `load_config`, and `validate_config` in `bin/claude-killswitch`, add positive & negative unit tests in `tests/test_static.sh`, and update the config table in both `README.md` and `README.zh-CN.md`.
- **Testing live without risking leaks**: Never stop a running proxy while Claude processes are active; use `sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch test` for zero-downtime `IP_BOUND_IF` + `pflog0` verification.
- **Rollback**: `sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch off` disarms immediately without disturbing Apple's PF ruleset; `sudo ./uninstall.sh` removes all installed components cleanly.
