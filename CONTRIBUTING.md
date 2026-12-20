# Contributing to claude-killswitch

Thank you for helping make `claude-killswitch` safer and more reliable across macOS versions and proxy setups.

## Development Rules

1. **macOS system `/bin/bash` (3.2) compatibility**:
   - Do **not** use Bash 4+ features (`declare -A`, `mapfile`, `${var,,}`, negative substring offsets `${var: -1}`, `|&`).
   - Any variable referenced in an `EXIT` trap must be a global variable (Bash 3.2 unsets `local` variables before running `EXIT` traps when a function returns).
2. **System binary paths**:
   - Scripts set `PATH="/usr/sbin:/usr/bin:/sbin:/bin"` and call macOS system binaries (`/sbin/pfctl`, `/usr/bin/python3`, `/usr/sbin/tcpdump`, `/usr/bin/dig`) so behavior does not depend on Homebrew or user shell profiles.
3. **Never touch `/etc/pf.conf` or call `pfctl -d`**:
   - All PF operations must remain scoped to `com.apple/050.ClaudeKillSwitch` and our own PF reference token.
4. **Never source user config files**:
   - All configuration keys must be explicitly allowlisted and validated in `load_config` / `validate_config`.

## Running Tests Locally (No `sudo` Required)

The static and template test suite runs completely non-destructively without root privileges and without touching live PF rules:

```bash
./tests/test_static.sh
```

It verifies:
- `bash -n` syntax checks on all shell scripts
- `shellcheck` (when installed)
- `plutil -lint` on the `LaunchDaemon` plist template
- Anchor rendering + real `/sbin/pfctl -nf` validation across config permutations (with/without Tailnet, extra IPv4/IPv6 CIDRs, quoted values, CRLF endings)
- Config-parser negative security tests (command injection rejection, duplicate/unknown keys, invalid CIDR rejection, non-loopback `MIHOMO_API`, symlink rejection)
- Unit regression tests (empty-anchor `pipefail` safety, `^anchor` regex vs `scrub-anchor`, permission-bit regexes, 64-bit `awk` string token comparison)
- Read-only CLI & `claude-gate` validation checks (`detect`, `help`, `version`, `claude-gate --help` & invalid env rejection)
- JSON / JS syntax validation on `examples/`

## Pull Request Checklist

- [ ] `./tests/test_static.sh` passes cleanly on macOS
- [ ] New config keys are documented in `config/claude-killswitch.conf.example`, `README.md`, and `README.zh-CN.md`
- [ ] No hardcoded user paths, hostnames, private IPs, or personal proxy node names
- [ ] If PF rules or `test` probes changed, verified live on macOS with `sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch test`
