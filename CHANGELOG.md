# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Rule 1 now also blocks `153.61.208.0/20`, part of the `153.61.0.0/16` allocation registered to Anthropic.

### Fixed
- `verify_live_kernel_state` now compares the contents of all 4 PF tables with the compiled anchor, not just their names. Previously a change that touched only table entries (`EXTRA_BLOCK_V4`, `EXTRA_BLOCK_V6`, `ALLOW_TAILNET`, or new default CIDRs) left the rule text identical, so `reload` and the watchdog reported the kill switch as armed without loading the new entries.

## [1.1.0] - 2026-12-20

### Added
- World-readable status export `/var/run/claude-killswitch.stats` (`0644`, root-owned), rewritten atomically on every watchdog cycle, on fail-closed, and on `off`. It carries kernel verification flags (`verified`, `pf_enabled`, `parent_attached`, `token_held`), the pinned `tun_if`, the fail-closed reason, and raw `pfctl -vsr` per-rule hit counters so unprivileged dashboards can visualize the kill switch without `sudo`.
- `daemon.log` now records when the watchdog reloads the anchor because live kernel state no longer matched (`Kernel state not verified; loading anchor ...`).

### Changed
- `uninstall.sh` removes the status export file.

## [1.0.0] - 2026-12-19

### Added
- Independent macOS XNU PF pure-deny sub-anchor (`com.apple/050.ClaudeKillSwitch`) with zero `pass` rules and zero floating state creation, loaded without modifying `/etc/pf.conf`.
- XNU `pf_match_uid()` safe `user >= 1` (`PF_OP_GE`) filtering to avoid `UID_MAX` (`2147483647`) spurious TCP RSTs against `root`-owned proxy cores, paired with unconditional Rule 1 drops for Anthropic AS399358 (`160.79.104.0/21`, `153.61.224.0/22`, `2607:6bc0::/32`), Statsig (`34.128.128.0/24`), and 6to4 (`proto 41`).
- Strict, non-sourced `0600 root:wheel` configuration file `/etc/claude-killswitch.conf` (rejecting duplicate/unknown keys, passing `MIHOMO_SECRET` over an in-memory `stdin` pipe, verifying unix socket ownership) with `reload`, `verify`, `detect`, `audit`, `status`, `on`, `off`, and zero-downtime `test` (`IP_BOUND_IF` + `pflog0` exact packet attribution).
- Self-healing 10-second `LaunchDaemon` (`local.claude-killswitch`) installed under `/Library/PrivilegedHelperTools/claude-killswitch/` with ancestor root-ownership chain verification, automatic log rotation, dedicated PF reference token lifecycle (`pfctl -E` / `pfctl -X`), and pre/post install connectivity rollback protection.
- Fail-closed boot-gate and CLI wrapper (`claude-gate`) with caller-`PATH` discovery for Homebrew/fnm/nvm/npm installations.
- Parameterized `install.sh` (`--tun-if`, `--auto`, `--config`, `--no-tailnet`, `--force-config`, `--allow-offline`) and verified `uninstall.sh` (`--purge`).
- Defense-in-depth examples for Mihomo/Clash (`examples/clash-override.js`) and `sing-box` (`examples/sing-box-server-guard.json`).
- Non-destructive static/unit test suite (`tests/test_static.sh`) and GitHub Actions macOS CI workflow.
- Full English (`README.md`), Chinese (`README.zh-CN.md`), architecture (`docs/architecture.md`), security (`SECURITY.md`), and contributing (`CONTRIBUTING.md`) documentation.
