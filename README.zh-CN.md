# claude-killswitch

[![CI (macOS)](https://github.com/Qmeasure/claude-killswitch/actions/workflows/ci.yml/badge.svg)](https://github.com/Qmeasure/claude-killswitch/actions/workflows/ci.yml)
[![Platform: macOS](https://img.shields.io/badge/platform-macOS%2013%2B-black.svg)](#运行条件与兼容性)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

[English](README.md) | **简体中文**

独立于代理软件的 macOS 原生 PF（Packet Filter）内核级断网保护工具。当代理客户端重启、崩溃、掉 TUN 或刚开机尚未就绪时，从系统内核层直接阻断 Claude 桌面版、Claude Code CLI 及后台进程走物理网卡裸连，防止真实 IP 与 DNS 泄露。

---

## 为什么需要独立的内核断网保护

代理客户端里的分流规则只在**代理进程与 TUN 虚拟网卡正常运行**时有效。一旦代理客户端重启、更新、崩溃，或者开机登录时比 Claude 晚启动几秒，macOS 会瞬间把出站流量切回物理网卡（`en0` / `en1`），Claude 后台进程会立刻向 Anthropic（`160.79.104.0/21`、`2607:6bc0::/32`）、Statsig 遥测（`34.128.128.0/24`）以及本地 DNS 发出直连请求。

`claude-killswitch` 把保护做在**代理软件之下**的 macOS XNU 内核层：

```text
                    ┌──────────────────────────────────────────┐
                    │     Claude 桌面版 / Claude CLI / 应用     │
                    │             (uid >= 1, 非 root)          │
                    └───────────┬──────────────────┬───────────┘
                                │                  │
                    代理正常    │                  │ 代理退出 / 崩溃 /
                    (经 TUN)    ▼                  │ 掉网卡 / 开机竞态
                    ┌───────────────────┐          ▼
                    │ 固定代理 TUN 网卡  │  ┌──────────────────────────────┐
                    │  (如 utun1024)    │  │  XNU PF 纯拦截子锚点          │
                    │  root 代理内核     │  │  com.apple/050.ClaudeKillSwitch
                    │     (uid = 0)     │  │  • 零 pass 规则、零状态表      │
                    └─────────┬─────────┘  │  • 无条件丢弃 Anthropic/Statsig│
                              │            │    （含 root 与 UID_MAX）      │
                              ▼            │  • 非 root 公网 TCP/UDP/DNS/  │
                       住宅出口代理         │    DoT/QUIC 在 ! $tun_if 拦截 │
                      （加密隧道）          └──────────────┬───────────────┘
                                                          ▼
                                                    内核层直接阻断
                                              （拦截非 TUN 的 TCP/UDP）
```

> **整机级生效范围说明**：规则 4 会拦截**全机所有非 root 进程绕过固定代理 TUN 的公网 TCP/UDP 流量**，而不仅限 Claude。使用前请知晓三项实际影响：
> 1. **公共 Wi-Fi 认证页（酒店/机场 Captive Portal）**：需临时运行 `sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch off` 完成网页登录后，再执行 `on` 恢复。
> 2. **系统 DNS 指向局域网路由器**：macOS `mDNSResponder` 以非 root 身份运行，规则 3 会拦截其向路由器 `:53` 发起的明文 DNS 查询，因此必须由代理 TUN 接管系统 DNS（如开启 Fake-IP 或 DNS 劫持）。
> 3. **其他 VPN 与 iCloud 专用代理**：绕过固定代理 TUN 的其他 VPN、iCloud Private Relay 或非 root 代理均会被规则 4 拦截；Tailscale 内网段（`100.64.0.0/10`、`fd7a:115c:a1e0::/48`）默认放行（`ALLOW_TAILNET=1`）。

---

## 核心特性

- **不修改 `/etc/pf.conf`**：仅把规则加载到苹果默认通配锚点 `anchor "com.apple/*"` 下的独立子锚点 `com.apple/050.ClaudeKillSwitch`，不影响 AirDrop、系统应用防火墙等其他系统规则。
- **纯拒绝、零状态表**：不含任何 `pass` 规则，不产生可跨网卡漂移的 floating state，TUN 一消失立刻断流。
- **采用 `user >= 1` 规避 XNU `UID_MAX` 误杀代理内核**：新版 macOS 上常见教程的 `user != 0` 会命中 XNU 未归属套接字哨兵值 `UID_MAX = 2147483647`，导致 `root` 代理内核间歇出现 `connection refused` 和 `broken pipe`；改为 `user >= 1` 后既拦住所有真实非 `root` 进程，又零误伤代理内核（详见下方原理）。
- **规则 1 无条件封死 Anthropic 与 Statsig**：不附带 `user` 条件，哪怕发包方是 `root` 或 `UID_MAX`，在非代理 TUN 接口发往 Anthropic 自有网段（`160.79.104.0/21`、`153.61.208.0/20`、`153.61.224.0/22`、`2607:6bc0::/32`）、Statsig（`34.128.128.0/24`）或 6to4（`proto 41`）的流量一律静默丢弃。
- **全协议防泄露**：覆盖 DNS（TCP/UDP 53，含局域网路由器 `:53` 和 Tailscale `100.100.100.100:53`）、DoT（853）、DoH（TCP 443）、QUIC（UDP 443）、IPv6 与未重组 IP 分片包。
- **Root 专属安装目录与自动防断网回滚**：可执行文件固定安装在 `/Library/PrivilegedHelperTools/claude-killswitch/`（Apple Silicon 与 Intel Homebrew Mac 上均为严格 `root:wheel` 所有），安装前校验父目录权限链，武装后若连通性异常会自动执行 `off` 回滚，防止误配把整台 Mac 锁断网。
- **10 秒自愈 `LaunchDaemon` 看门狗**：开机自动武装，每 10 秒核验内核实时规则、表、父锚点与自有 PF 引用令牌（`pfctl -E` / `pfctl -X`，绝不调用 `pfctl -d`），并自动轮转 `daemon.log`。
- **不关代理的零停机端到端验收（`test`）**：全程保持代理运行，用 `IP_BOUND_IF` 与 `/usr/bin/dig` 把探针强行绑到物理网卡发包，同时校验错误码、精确 PF 子规则计数递增与 `pflog0` 逐包归因。
- **开机门禁包装器（`claude-gate`）**：拒绝在 root 武装标记过期或代理 TUN 未处于 `UP,RUNNING` 时拉起 Claude 桌面版或命令行。
- **供监控面板读取的状态文件**：看门狗每轮都会写出 `/var/run/claude-killswitch.stats`（`0644`），包含内核核验结果和每条规则的拦截计数，不带特权的监控面板无需 `sudo` 即可可视化 Kill Switch。详见[供监控面板读取的状态文件](#供监控面板读取的状态文件)。

---

## 运行条件与兼容性

- **macOS 13+**（已在 macOS 15+ 的 Apple Silicon 与 Intel 机型实测）。
- **Xcode Command Line Tools**（`xcode-select --install`），提供系统 `/usr/bin/python3`。
- **开启 TUN 模式且转发核心以 `root`（`uid=0`）运行的代理客户端**。

| 代理客户端 | 兼容状态 | 说明 |
| --- | :---: | --- |
| Clash Verge Rev（服务模式 + TUN） | 已实测 | `detect` / `audit` / `test` 自动识别 |
| Clash Party / Mihomo Party（TUN 服务） | 已实测 | `detect` / `audit` / `test` 自动识别 |
| ClashX Meta / Mihomo 命令行（`sudo`）/ `sing-box`（`sudo`） | 支持 | 需以 `uid=0` 运行核心；如需策略组校验，填写 `MIHOMO_API` |
| Surge / Stash Mac / App Store 网络扩展类客户端 | 未验证 | **仅当实际转发核心以 `uid=0` 运行时可用**；用户态核心会被规则 4 拦截（安装器探测断网会自动回滚） |
| 仅 HTTP 代理、未开 TUN 或非 root 内核 | 不支持 | PF 规则依赖固定 TUN 网卡且放行 `uid=0` 转发核心 |

> **务必固定 TUN 网卡名**：请在代理客户端的 TUN 设置中显式固定设备名（例如 Mihomo / Clash 的 `tun.device: utun1024`），防止重启电脑后系统分配新的 `utun` 编号导致规则失配。

---

## 快速开始

### 1. 克隆仓库并探测本机网络环境（无需 `sudo`）

```bash
git clone https://github.com/Qmeasure/claude-killswitch.git
cd claude-killswitch
./bin/claude-killswitch detect
```

命令会列出当前活跃的 `utun*` 网卡、标注 `198.18.x.x` Fake-IP 代理 TUN 候选、检查代理核心是否以 `root` 运行，并给出可直接执行的安装命令。

### 2. 安装并立即武装

```bash
# 方式 A：显式指定固定 TUN 网卡名（推荐）
sudo ./install.sh --tun-if utun1024

# 方式 B：当本机仅有唯一一个 198.18.x.x Fake-IP TUN 时自动识别
sudo ./install.sh --auto

# 可选：若不使用 Tailscale，排除 100.64.0.0/10 与 fd7a:115c:a1e0::/48
sudo ./install.sh --tun-if utun1024 --no-tailnet
```

安装脚本会先做 TUN 就绪与 `pfctl -nf` / `plutil -lint` 预检，把主程序安装到 `/Library/PrivilegedHelperTools/claude-killswitch/`（仅当 `/usr/local/{sbin,bin}` 严格归属 `root` 时才额外建立软链），等待内核验证通过，并在武装后复测连通性；若武装前在线、武装后立刻失联，会自动执行 `off` 回滚恢复网络。

### 3. 运行零停机验收测试

```bash
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch test
```

全程无需退出或重启代理。负向探针绑定物理网卡验证内核逐包拦截，正向测试随后验证代理连通性与 10 路并发访问下对代理服务器 0 误拦、0 内核丢包。

### 4. 按需补充配置与开机门禁

编辑 `/etc/claude-killswitch.conf`（默认 `0600 root:wheel`）可开启 Mihomo 住宅节点白名单校验、禁用机房出口 IP 检查、自定义扩展拦截网段或修改连通性测试地址（中国大陆用户可将 `DIRECT_TEST_URL` 改为 `https://www.baidu.com`），改完后执行重载：

```bash
sudo nano /etc/claude-killswitch.conf
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch reload
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch test --check-anthropic
```

建议同步关闭“系统设置 → 通用 → 登录项”里的 **Claude.app** 开机自启，日常通过 `/Library/PrivilegedHelperTools/claude-killswitch/claude-gate desktop` 启动桌面版，或在 `~/.zshrc` 中加入：

```bash
alias claude='/Library/PrivilegedHelperTools/claude-killswitch/claude-gate cli'
```

---

## 常用命令

所有 root 命令的标准入口为 `/Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch`（当 `/usr/local/sbin` 归属 root 时也会同步创建 `/usr/local/sbin/claude-killswitch` 软链；注意 macOS 默认 `$PATH` 不含 `/usr/local/sbin`）。

| 子命令 | 权限 | 用途 |
| --- | :---: | --- |
| `detect` | 普通用户 | 探测本机 `utun*`、物理网卡、路由器与代理核心 UID |
| `audit` | 普通用户 / `sudo` | 只读 4 维风险体检（加 `sudo` 可同时读取 `0600` 配置并校验内核 PF 状态） |
| `status` | `sudo` | 查看暂停状态、PF 状态、实时规则计数与 TUN 网卡 |
| `verify` | `sudo` | 内核规则与武装标记全部匹配时返回 `0`，否则返回 `1` |
| `test [phys_if] [--check-anthropic]` | `sudo` | 运行不关代理的 `IP_BOUND_IF` + `pflog0` 零停机验收 |
| `reload` | `sudo` | 校验 `/etc/claude-killswitch.conf`、重渲染 PF 锚点并重新武装 |
| `off` | `sudo` | 持久暂停看门狗、清空子锚点并释放自有 PF 引用令牌 |
| `on` | `sudo` | 解除暂停并立即重新武装 |
| `claude-gate {desktop\|cli\|check}` | 普通用户 | 核对 root 武装标记新鲜度与 TUN `UP,RUNNING` 后再启动 Claude |

---

## 配置项说明（`/etc/claude-killswitch.conf`）

默认权限为 **`0600 root:wheel`**（升级安装时默认保留，如需重置模板请同时传入 `--force-config` 与 `--tun-if`/`--auto`/`--config`），按 `KEY=VALUE` 逐行严格解析，绝不经过 shell `source` 执行，且拒绝重复键。完整注释示例见 [`config/claude-killswitch.conf.example`](config/claude-killswitch.conf.example)。

| 配置项 | 默认值 | 说明 |
| --- | --- | --- |
| `TUN_IF` | *（必填）* | 固定的代理 TUN 网卡名（`^utun[0-9]+$`） |
| `ALLOW_TAILNET` | `1` | 是否放行 Tailscale 内网 peer 网段（`100.64.0.0/10`、`fd7a:115c:a1e0::/48`）；设为 `0` 仅放行局域网 |
| `EXTRA_BLOCK_V4` / `EXTRA_BLOCK_V6` | *（空）* | 逗号分隔的扩展 CIDR，追加进规则 1 做无条件硬拦截 |
| `FAIL_CLOSED_KILL` | `0` | 设为 `1` 时，若 PF 核验失败会自动终止本机 Claude 进程 |
| `CLAUDE_GROUP` | *（空）* | Mihomo / Clash 中专供 Claude 的策略组名，用于 `audit` 与 `test` 校验 |
| `ALLOWED_CLAUDE_NODES` | *（空）* | 逗号分隔的住宅节点白名单，`test` 会核对 `CLAUDE_GROUP` 仅包含白名单节点 |
| `FORBIDDEN_EGRESS_IPS` | *（空）* | 禁止作为 Claude 出口出现的机房 / VPS IP 列表 |
| `PROXY_SERVER_IPS` | *（空）* | 上游代理服务器 IP，用于 `pflog0` 零误拦断言（留空时自动检测活跃 root 出站对端） |
| `EXPECTED_CLAUDE_LOC` | *（空）* | 期望 Anthropic trace 返回的 2 位国家码（如 `US`） |
| `VERIFY_ANTHROPIC_TRACE` | `auto` | `auto`（仅在白名单校验通过或显式传 `--check-anthropic` 时探测）、`always` 或 `never` |
| `MIHOMO_API` / `MIHOMO_SECRET` | *（自动探测）* | 可选 unix socket 路径或本地环回控制器（`http://127.0.0.1:<端口>`）；密钥经内存 stdin 管道传递 |
| `PROXY_TEST_URL` | `https://1.1.1.1/cdn-cgi/trace` | 通用代理连通性探测地址 |
| `DIRECT_TEST_URL` | `https://www.apple.com/library/test/success.html` | 10 路并发连通性探测地址（大陆地区可改为 `https://www.baidu.com`） |

---

## 为什么必须写 `user >= 1` 而不是 `user != 0`

不少 macOS PF 教程用 `user != 0` 企图放行 `root`（`uid=0`）代理核心、拦截普通用户。但在新版 macOS XNU 内核上，这样写会间歇性打断 `root` 代理核心的正常外连，出现 `connect: connection refused` 和 `broken pipe`。

根因在苹果 XNU 内核源码 `bsd/net/pf.c`：当连接刚 `close()` 重传 `FIN` 或高并发查询 PCB 哈希表出现竞争时，`pf_socket_lookup()` 查不到包的归属套接字，XNU 会把 UID 设为哨兵值 `UID_MAX`（`2147483647`）。而 `pf_match_uid()` 写着：

```c
if (u == UID_MAX && op != PF_OP_EQ && op != PF_OP_NE) {
    return 0;
}
```

| 套接字 UID | `user != 0`（`PF_OP_NE`） | `user >= 1`（`PF_OP_GE`） | 实际效果 |
| --- | :---: | :---: | --- |
| `0`（`root` 代理核心） | 放行 | 放行 | 代理出站正常 |
| `2147483647`（`UID_MAX` 未归属） | **误杀** | **放行** | 彻底消除对代理核心的虚假 RST |
| `1..65535`（普通用户与非 root 服务） | 拦截 | 拦截 | 正常拦截 Claude、浏览器及后台进程 |
| `4294967294`（`nobody` / `-2`） | 拦截 | 拦截 | 无符号比较仍满足 `>= 1` |

规则 3–4 改用 `user >= 1` 后会跳过 `UID_MAX` 包，因此**规则 1 刻意不加任何 `user` 条件**，对 Anthropic AS399358 与 Statsig 网段做无条件硬拦截。完整原理与覆盖边界见 [`docs/architecture.md`](docs/architecture.md)。

---

## 供监控面板读取的状态文件

读取 PF 的拦截计数通常需要 root（`/dev/pf`）。为了让本机不带特权的监控面板也能展示 Kill Switch 的运行情况，看门狗在每次 `arm`（每 10 秒）、进入 fail-closed 以及执行 `off` 时，都会原子地重写 `/var/run/claude-killswitch.stats`。该文件属主为 `root`，权限 `0644`（任何用户可读），不含任何密钥。

```text
# claude-killswitch stats v1
version=1.1.0
updated_epoch=1797830219
verified=1              # 1 表示本轮内核状态与锚点文件一致
reason=                 # fail-closed 的原因；执行 off 后为 "paused"
pf_enabled=1
parent_attached=1       # 主规则集里存在 anchor "com.apple/*"
token_held=1            # 本工具自己的 PF 启用引用令牌仍有效
tun_if=utun1024
--- rules ---
<pfctl -a com.apple/050.ClaudeKillSwitch -vsr 的原始输出>
```

`--- rules ---` 之后是未经改动的 `pfctl -vsr` 输出：每条 `block ...` 规则下面跟一行 `[ Evaluations: ... Packets: ... Bytes: ... States: ... ]` 计数。计数从锚点上次加载起累计，重新加载后清零。可按规则文本分组：`<anthropic_v4>`、`<anthropic_v6>` 或 `proto ipv6`（规则 1）、`fragment`（规则 2）、端口 `53` / `853`（规则 3）、`<local_v4>` / `<local_v6>`（规则 4 兜底）。规则 1 只要计到包，就说明有进程试图绕开 TUN 直连 Anthropic 或 Statsig，并已被丢弃。

`/Library/Logs/claude-killswitch/daemon.log` 只记录状态变化（锚点加载、fail-closed、暂停），可以直接当作事件时间线。

---

## 纵深防御配套示例

本机内核断网保护负责堵住“掉 TUN / 代理崩溃 / 开机竞态”导致的裸连。如需补齐客户端与服务端防线，可参考仓库内置通用示例：

1. **客户端纯住宅白名单覆写**：[`examples/clash-override.js`](examples/clash-override.js) — 过滤 Claude 策略组里的非住宅节点，节点缺失时 fail-closed 切为 `["REJECT"]`。
2. **服务端非住宅入口硬拒绝**：[`examples/sing-box-server-guard.json`](examples/sing-box-server-guard.json) — 在普通机房入站直接拒绝 Anthropic 域名与网段，防止客户端规则误配导致机房 IP 外泄。

---

## 应急关闭与彻底卸载

```bash
# 临时关闭（只清空 com.apple/050.ClaudeKillSwitch 并释放自有 PF token，不影响系统 PF）
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch off

# 恢复开启
sudo /Library/PrivilegedHelperTools/claude-killswitch/claude-killswitch on

# 卸载（默认保留 /etc/claude-killswitch.conf 与日志）
sudo ./uninstall.sh

# 彻底卸载（含配置文件与日志）
sudo ./uninstall.sh --purge
```

---

## 更多文档

- [架构设计与 XNU PF 原理解析（英文）](docs/architecture.md)
- [安全策略与威胁模型](SECURITY.md)
- [参与贡献与免 sudo 静态测试](CONTRIBUTING.md)
- [更新日志](CHANGELOG.md)

## 开源协议

[MIT](LICENSE)
