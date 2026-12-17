# Xray Setup — VLESS + TCP + REALITY + Vision 独立安装脚本

只装一个东西：Xray 核心的 VLESS+TCP+REALITY+Vision 入站。独立 systemd 服务 `xray-reality`、独立目录 `/usr/local/etc/xray-reality`，不修改机器上已有的 sing-box / 其他 Xray 安装和它们的配置。

> 版本：v1.9.5（VLESS 端口新增随机选项：在 443/自定义之外，新装交互选 3、`XRAY_PORT=random`、或已装的在 `xr` 菜单第 14 项输 `r`，即抽一个随机高位端口 20000–32766——低于 Linux 默认临时端口段 32768+，避开已知服务口、回落站 10443、acme 的 80、另一入站、当前端口与 Hy2 跳跃段，抽中后用 ss 验空闲、被占重抽（上限 100 次，超限报错不改现状）。抽到的数字记入 state（`random` 永不写入），重跑不带参数保持该端口不再重抽，再要 random 才换新。both 模式 `XRAY_SELF_PORT=random` 同理。注意随机高位口不如 443 伪装性好，适合 443 被占/被封时用，云面板需放行抽到的端口）
> v1.9.4（VLESS 端口可二选一：新装交互可选 443/自定义、非交互默认 443，`XRAY_PORT=<端口>` 指定；已装的用 `xr` 菜单第 14 项或 `XRAY_PORT=<新端口>` 重跑切换，凭据不变、链接与订阅自动刷新，客户端需同步改端口。端口记入 state，重跑不带参数保持不变——修掉旧版重跑默认回 443 且换端口会重生凭据的坑。both 模式主入站用 `XRAY_PORT`、self 入站用 `XRAY_SELF_PORT`，撞号时未显式指定的 self 口自动避让；self/both 选 10443/80 会被拒绝；Hy2 是 UDP，与 VLESS TCP 同号不冲突）
> v1.9.3（修复 acme.sh 新版拒绝 ec-256 导致 self 模式证书签发失败：签发改用 ec-384，2026-12-15 NTT 新机实测触发）
> v1.9.2（新增换段设置：`xr` 菜单第 13 项「重新生成随机跳跃段」，或 `XRAY_HY2_HOP_PORTS=random` 重跑——给已记录旧段的机器换一段新的随机 8192 口段并存入 state；换段后需同步改云面板放行段与重新导入链接，订阅自动刷新）
> v1.9.1：端口跳跃默认范围改为每台随机：首次开启且未指定 `XRAY_HY2_HOP_PORTS` 时，随机生成一段 8192 口（10000–32766）并存入 state，之后重跑/开关都不变；已记录范围的机器不受影响。
> v1.9.0：新增 Hy2 端口跳跃 `XRAY_HY2_HOP=on`：iptables REDIRECT 把整段 UDP 端口映射到 Hy2 监听口，`xr` 菜单第 12 项可开关，详见下文 Hysteria2 专节。
> v1.8.1：网络调优缓冲上限可调 `XRAY_NET_TUNE_BUF`（MiB，默认 32，存 state）；v1.8.0 新增内核网络调优（默认开，`xr` 菜单第 11 项）。
> v1.7.0：新增订阅托管：self/both 模式下回落站可托管订阅文件，`xr` 菜单第 10 项生成/查看/重置，另有 `--sub-url` 与 `XRAY_SUB=on`，详见下文专节。
> v1.6.1：修一个重跑坑：旧版用 `systemctl enable --now`，对**已在运行**的服务不重启——重跑后新配置只落在磁盘上、进程还跑旧配置（实测症状：Hy2 配置已写入、服务显示 active、但 UDP 根本没监听、客户端全是 -1）。v1.6.1 起重跑显式 restart，并加了 Hy2 UDP 监听自检。
> v1.6：新增可选 Hysteria2 入站 `XRAY_HY2=on`：与 VLESS 同一个 Xray 进程、官方 finalmask 方案，详见下文专节；`xr` 菜单第 8 项可开关。
> v1.5：Xray 核心可自助升级：`xr` 菜单第 6 项或 `XRAY_VERSION=latest` 直接查 GitHub 最新版并升级，官方哈希照常校验；装过的核心版本记入 state，重跑永不静默降级。另修复 v1.4 的 state 读回 bug——回落站选择此前实际记不住，v1.5 起真正生效。
> v1.4 起：可选 nginx 回落站（`XRAY_FALLBACK=nginx`）+ 快捷命令 `xr` 管理菜单。
> v1.3 起一步到位：缺证书自动签发（含自动装 acme.sh）、缺工具自动 apt 安装、ufw 已启用时自动放行端口。
> v1.2 新增 both 组合模式：external 与 self 两个入站一次装好。
> v1.1 起 `minClientVer` 默认为 26.0.0（严格，只收 Xray 内核客户端）；需要放行 sing-box 系客户端（Karing）时用 `XRAY_MIN_CLIENT_VER=1.0.0` 重跑。

## 安装命令

前置要求：

- root 权限；Debian/Ubuntu 等带 systemd 的 Linux
- 能直连 GitHub（脚本要下载 Xray 官方包并验哈希）
- 云面板/防火墙放行要用的 TCP 端口（默认 443）
- self/both 模式另需：域名 A 记录已指向本机（CF 灰云仅 DNS）。证书**不用预先准备**：没有时脚本自动用 acme.sh 签发（acme.sh 没装也会自动装；签发走 standalone，需要 TCP 80 临时空闲且云面板放行 80）。缺 curl/unzip/python3 时脚本会尝试 apt 安装

### 方式一：从 GitHub 下载（推荐）

```bash
curl -fsSLO https://raw.githubusercontent.com/signyf/xray-reality-setup/main/xray-setup.sh
less xray-setup.sh   # 先审后跑，不要管道直接执行
```

默认 external 模式（dest = files.pythonhosted.org）：

```bash
sudo bash xray-setup.sh
```

self 模式（自己的域名当 SNI/dest）：

```bash
sudo XRAY_DEST_MODE=self XRAY_DOMAIN=node.example.com bash xray-setup.sh
```

both 组合模式（external + self 一次装好，两个入站共用一套凭据）：

```bash
sudo XRAY_DEST_MODE=both XRAY_DOMAIN=node.example.com bash xray-setup.sh
```

### 方式二：用离线 zip 包

```bash
unzip Xray_Setup_v1.9.5.zip
cd Xray_Setup_v1.9.5
sudo bash xray-setup.sh
```

### 装完验证与取链接

```bash
systemctl status xray-reality        # 应为 active (running)
sudo bash xray-setup.sh --print-link # 重新打印客户端分享链接
```

或直接看 `/usr/local/etc/xray-reality/client-info.txt`。

## 三种 dest 模式

1. **external（默认）**：借 files.pythonhosted.org 的握手。

   ```bash
   sudo bash xray-setup.sh
   ```

2. **self（自己的域名）**：域名解析指向本机（Cloudflare 托管可以，必须灰云“仅 DNS”；开小黄云代理不行）。脚本在本机 127.0.0.1:10443 起一个回落 HTTPS 小站（默认 python3，可选独立 nginx 实例：`XRAY_FALLBACK=nginx`；独立服务 xray-fallback），挂你域名的真证书，REALITY 的 dest 指向它。证书按顺序找：`XRAY_CERT`/`XRAY_KEY` 显式路径 > `~/.acme.sh/<域名>_ecc` > `~/.acme.sh/<域名>` > `/etc/letsencrypt/live/<域名>`；**都找不到就自动签发**（acme.sh + Let's Encrypt standalone，ECC；acme.sh 没装先自动装），不默默退自签。acme.sh 管理的证书还会登记续期钩子：续期后新证书自动落到脚本配置目录并重启回落站，不用管。

   ```bash
   sudo XRAY_DEST_MODE=self XRAY_DOMAIN=node.example.com bash xray-setup.sh
   ```

   回落站的页面在 `/usr/local/etc/xray-reality/webroot/index.html`，可替换。注意：该子域名不要留 AAAA 记录（机器没有公网 IPv6 时客户端会撞墙）；域名若设了 CAA，需允许 letsencrypt.org 签发。

3. **both（组合）**：上面两个入站一次装进同一个 Xray 进程——external 在 `XRAY_PORT`（默认 443）、self 在 `XRAY_SELF_PORT`（默认 8443），共用同一套 UUID / 密钥 / shortId，装完打印两条链接。一个 REALITY 入站只能带一个 dest，所以“组合”的实现就是两个入站并排（与 v2ray-agent 的组合安装同一思路）。

   ```bash
   sudo XRAY_DEST_MODE=both XRAY_DOMAIN=node.example.com bash xray-setup.sh
   ```

## VLESS 端口选择与切换（v1.9.4 起，随机端口 v1.9.5 起）

- **新装**：交互终端里直接跑会问「1) 443（默认） 2) 自定义端口 3) 随机高位端口」；非交互（管道/脚本调用）默认 443，保持旧行为。也可以直接指定：`sudo XRAY_PORT=2053 bash xray-setup.sh`，或随机：`sudo XRAY_PORT=random bash xray-setup.sh`。
- **随机端口（v1.9.5）**：三种用法——新装交互选 3、`XRAY_PORT=random`（both 模式 self 入站用 `XRAY_SELF_PORT=random`）、已装的在 `xr` 菜单第 14 项输 `r`（菜单会先抽好并显示端口，确认后才切换）。「靠谱」的定义：随机范围 20000–32766（高位，但低于 Linux 默认临时端口段 32768+，不会和本机出站连接撞口）；避开该范围内已知服务口（25565、27015–27030、32400 等）、回落站 10443、acme 续期的 80、另一入站的端口、当前正用的端口、以及已记录的 Hy2 跳跃段；每抽一个都用 `ss` 验空闲，被占自动重抽，上限 100 次，超限报错且不改现状。抽到的**数字**记入 state（`PORT`/`SELF_PORT`），`random` 这个词永不写入——重跑不带参数保持抽到的端口、不会重抽；再跑一次 `XRAY_PORT=random` 才换一个新随机口。凭据不变、链接与订阅同步刷新，沿用 v1.9.4 切换路径。**提醒**：随机高位端口不如 443 伪装性好（REALITY 流量跑高位口更显眼，443 看起来就是普通 HTTPS），适合 443 被占/被封时用；云面板/安全组需放行抽到的 TCP 端口。
- **已装切换**：`xr` 菜单第 14 项「switch VLESS port, incl. random」（输数字切指定端口、输 `r` 切随机端口），或 `sudo XRAY_PORT=2053 bash xray-setup.sh` / `sudo XRAY_PORT=random bash xray-setup.sh` 重跑。凭据（UUID/密钥/shortId）不变，只换端口；分享链接与订阅文件自动按新端口刷新，**客户端必须同步改端口**（重新导入链接或刷新订阅），云面板/安全组记得放行新 TCP 端口。self 模式下订阅 URL 本身也走这个端口，换端口后订阅 URL 的端口一起变，要更新客户端里的订阅地址。
- **记入 state**：端口存 `state.env` 的 `PORT`（both 另有 `SELF_PORT`），重跑不带参数保持当前端口，不会回 443。
- **both 模式**：主入站（external）用 `XRAY_PORT`，self 入站用 `XRAY_SELF_PORT`（默认 8443）；菜单第 14 项会先问改哪一个。若主端口选到 self 入站的端口、且 `XRAY_SELF_PORT` 未显式指定，self 入站自动避让到 8443 起的下一个可用候选并打印说明；两个都显式指定成同号则直接报错。
- **占用与保留口**：目标端口被其他进程占（比如 443 被 sshd 占）会明确报出占用者并拒绝切换、不改现状——先把 sshd 挪走（注意保留一个能用的 SSH 端口）或换个 VLESS 端口。self/both 模式下选 10443（本机回落站）或 80（acme.sh 续期要用）会被拒绝。Hy2 是 UDP，与 VLESS 的 TCP 同号不冲突（例如 VLESS TCP 443 + Hy2 UDP 443 可共存）。
- 端口校验：1–65535 整数，非法输入报错退出、不动现有安装。

## Hysteria2 入站（可选，v1.6 起）

```bash
sudo XRAY_HY2=on bash xray-setup.sh        # 任意 dest 模式都可叠加
```

- 与 VLESS 装在**同一个 Xray 进程**里（同一个服务、同一份配置多一个入站），用的是 Xray 官方的 Hy2 方案，不是另起 sing-box：协议 `hysteria`（version 2）、QUIC/TLS 传输、**Salamander 混淆走官方 `finalmask`**（旧式协议内 obfs 的官方替代）、外加 HTTP/3 masquerade 伪装代理（探测者会被反代到 bing）。
- 默认 UDP **8443**（`XRAY_HY2_PORT` 可改）。**与 sing-box 的 Hy2 不能共用同一个 UDP 端口**——机器上已有 sing-box-hy2 占着 8443 时，要么给 Xray 的 Hy2 换端口，要么先退掉 sing-box 那个；脚本检测到 UDP 端口被别人占用会直接报错说明。
- **端口跳跃（v1.9 起，`XRAY_HY2_HOP=on`）**：Xray 的 Hy2 只监听一个 UDP 口，跳跃在系统层做——iptables REDIRECT 把整段端口（`XRAY_HY2_HOP_PORTS`；v1.9.1 起默认是首次开启时随机生成的 8192 口段，位于 10000–32766、避开系统临时端口区，生成后存 state 不再变）映射到监听口，和官方 Hysteria2 服务端内部用的同一招。规则由生成的 `/usr/local/etc/xray-reality/hop-rules.sh` 持有，oneshot 服务 `xray-hy2-hop` 负责开机重放；关掉跳跃、关掉 Hy2 或卸载都会把规则清干净。客户端侧：分享链接带 `mport=<范围>`、订阅 clash.yaml 带 `ports` + `hop-interval`（`XRAY_HY2_HOP_INTERVAL`，默认 30 秒）；不认跳跃的客户端照样能连主端口。选择与范围存 state（`HY2_HOP`/`HY2_HOP_PORTS`/`HY2_HOP_INTERVAL`），重跑不带参数保持，`xr` 菜单第 12 项可开关。**云面板/安全组必须放行整段 UDP 范围，不只是监听口**；ufw 已启用时脚本会自动放行整段。
- 证书按优先级：`XRAY_HY2_CERT`/`XRAY_HY2_KEY` 显式指定 > 本机域名证书（self/both 模式现成的，或 external 模式下显式给 `XRAY_DOMAIN`，同样自动查找/签发） > 自动生成的自签证书（SNI 默认 www.bing.com）。auth 与 obfs 密码首次生成后存 state，重跑不换；关掉再开（`XRAY_HY2=off` 重跑，或 `xr` 菜单第 8 项）密码也保留，旧链接继续有效。
- 客户端链接：域名证书模式不带 pin（证书会续期，钉死会断）；自签/自备证书模式带 `pinSHA256`（叶子证书 DER 的 SHA-256）。客户端须用 **Xray 内核**（v2rayN / v2rayNG）；sing-box 内核客户端要用 Hy2 需贴完整证书 PEM（自签证书在 `/usr/local/etc/xray-reality/hy2-cert.pem`），链接里的 pinSHA256 对它们无效。
- 需要 Xray 核心 ≥ 26.3.27（Hy2 传输 2026 年才进核心），版本不够脚本会直接报错并提示升级核心。
- **手写 Xray JSON 配置的注意**：26.x 起 `allowInsecure` 已被删除（写了直接报错），证书钉扎改用 `pinnedPeerCertSha256`（单个 hex 字符串，逗号可分隔多个）；旧字段 `pinnedPeerCertificateChainSha256` 会被静默忽略——验证会掉回系统 CA 然后失败。分享链接不受影响，客户端自己会翻译。
- 另一个 26.x 行为：freedom 出站对 vless/hysteria 等入站**默认拦截内网目标**（防 SSRF），所以经节点访问局域网/内网地址会被黑洞——这是官方默认，不是配置错误。

## 订阅托管（可选，v1.7 起，self/both 模式）

v2ray-agent 式订阅：回落站的 webroot 下按随机 token 路径托管两个生成文件，客户端填 URL 订阅，不用再手动导入链接或配置文件：

- `https://<域名>[:端口]/<token>/clash.yaml` — 完整 Mihomo 配置（节点 + 基础策略组/规则），给 OpenClash / Clash Verge；
- `https://<域名>[:端口]/<token>/v2ray.txt` — 全部节点链接的 base64，给 v2rayN / v2rayNG。

```bash
xr          # 菜单第 10 项：生成/刷新、重置 token、关闭
sudo bash xray-setup.sh --sub-url   # 只打印当前订阅 URL
sudo XRAY_SUB=on bash xray-setup.sh # 安装/重跑时顺带开启
```

- 内容含本机全部节点：VLESS（按模式一到两个）、Hy2（开启时）、以及同机独立 AnyTLS 包（探测到其配置时自动并入，密码/端口读其 config.json，地址用本机域名）。
- token 首次生成后存 state（`SUB_TOKEN`），重跑不换、URL 不变；脚本重跑结束时自动刷新文件内容（开关 Hy2、改端口后订阅端拉到的就是新节点）。重置 token 后旧 URL 立即失效（旧目录删除）。
- clash.yaml 里 VLESS 节点带 `support-x25519mlkem768: true`（新版核心 REALITY 必需，缺了 Mihomo 连不上）；Hy2 用自签/自备证书时带 `skip-cert-verify: true`（域名证书时正常校验）。
- 订阅 URL 等于全部节点凭据，只存放在 state.env（0600）与你自己的客户端里，不要外发；不需要时菜单里关掉即可。external 模式没有本机回落站，不提供订阅托管。

## 网络调优（v1.8 起，默认开）

长距离链路跑不满带宽，多半不是线路问题，是内核缓冲区太小：系统默认 `rmem_max`/`wmem_max` 只有 212992（208 KiB），150ms RTT 下单条 TCP 的窗口上限就这么大，1 Gbps 链路实际只能跑出约 120 Mbps。按 BDP 算（1 Gbps × 150 ms ≈ 19 MB），把上限提到 32 MiB 并对齐 `tcp_rmem`/`tcp_wmem` 第三段，实测单线程可从 15 MB/s 提到 50 MB/s 量级（DMIT 小机实测记录，线路为 CN2 GIA）。

脚本写入 `/etc/sysctl.d/99-xray-net-tune.conf`（99 前缀保证 sysctl.d 内最后加载），内容：

| 参数 | 值 | 作用 |
| --- | --- | --- |
| `net.core.rmem_max` / `net.core.wmem_max` | `33554432` | 核心变量：socket 缓冲上限 208 KiB → 32 MiB（MiB 数可用 `XRAY_NET_TUNE_BUF` 改，见下） |
| `net.ipv4.tcp_rmem` / `net.ipv4.tcp_wmem` | 第三段对齐 `33554432` | 不对齐的话自动调优卡在旧上限 |
| `net.ipv4.tcp_congestion_control` | `bbr` | BBR 不靠丢包判断拥塞 |
| `net.core.default_qdisc` | `fq` | BBR 标配；脚本同时对当前默认路由网卡立即 `tc qdisc replace`，不用等重启 |
| `net.ipv4.tcp_mtu_probing` | `1` | PMTU 黑洞探测，中间设备丢 ICMP 时自动降 MTU |
| `net.ipv4.tcp_fastopen` | `3` | 客户端+服务端都开，省一次 RTT |
| `net.ipv4.tcp_slow_start_after_idle` | `0` | 长连接空闲后不重新慢启动 |
| `net.ipv4.tcp_tw_reuse` | `1` | TIME_WAIT 复用，减少端口耗尽 |

- `tcp_notsent_lowat` **故意不设**：网上教程把它设成最大值等于取消发送队列背压，大文件传输反而更慢，保持内核默认。
- 开关：`XRAY_NET_TUNE=off`，或 `xr` 菜单第 11 项。选择记入 state（`NET_TUNE`），重跑按记录执行、不会静默改回；关掉时删除 sysctl 文件（已生效的内核值保留到重启或手动 `sysctl` 重置）。卸载脚本时一并删除该文件。
- 缓冲上限可调（v1.8.1）：`XRAY_NET_TUNE_BUF=<MiB>`（整数 4–1024，默认 32），同时决定 `rmem_max`/`wmem_max` 与 `tcp_rmem`/`tcp_wmem` 第三段。选择记入 state（`NET_TUNE_BUF`），重跑不带参数保持。它是上限不是分配量——每条连接实际用多少由内核按 BDP 自动调，200M 到 1G 的机器默认 32 都够；只有内存特别小的机器才值得往下压。
- `/etc/sysctl.conf` 在 systemd-sysctl 里比 sysctl.d 更晚加载：里面若有 `net.core`/`net.ipv4` 同名行会盖掉调优，脚本检测到会打印警告，需自行处理那几行。
- 容器型 VPS（OpenVZ/LXC）内核没有 BBR 模块时脚本会警告并跳过拥塞控制，其余参数照常写入。

## 与 v2ray-agent 的区别（为什么另写一个）

- Xray 版本写死 26.10.31，下载后先用官方 .dgst 校验 SHA2-256 再安装，不追滚动 master；脚本本身版本固定、可全文审计。
- dest 默认 files.pythonhosted.org（Fastly，不在任何已知脚本默认池），不从域名池里随机抽；shortId 首次运行随机生成，不用全网同款模板值。（脚本行数：v1.5 为 915 行，v1.6 加 Hy2 后 1138 行。）
- minClientVer 默认 26.0.0（严格）：只收当前世代的 Xray 内核客户端，sing-box 系客户端（Karing，其握手里报的是老版本）会被拒绝——旧形状的 ClientHello 在现今流量里更扎眼，这正是要拒的。它不是加密防线（准入靠 REALITY 密钥认证），是伪装新鲜度门槛。注意在 Xray 26.10.31 上把该字段留空等于不检查，所以严格必须写显式版本号。
- UUID / REALITY 密钥 / shortId 首次生成后存盘（state.env，0600），重跑不换，已导入的客户端不会失效。

## 常用开关（环境变量）

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `XRAY_PORT` | state 记录/443 | VLESS TCP 监听端口：新装交互可选 443/自定义/随机，非交互默认 443；填 `random` 抽随机高位口 20000–32766（验空闲、避让规则见上文，抽到的数字记入 state）；重跑带新值即切换端口（凭据不变），不带则保持 state 记录；被其他程序占用会报出占用者并拒绝；both 模式下是 external 入站的端口，也可用 xr 菜单第 14 项切换（输 `r` 为随机） |
| `XRAY_SELF_PORT` | state 记录/8443 | both 模式下 self 入站的 TCP 端口；填 `random` 同样抽随机高位口（避开主口）；与 `XRAY_PORT` 撞号且未显式指定时自动避让，显式同号报错 |
| `XRAY_MIN_CLIENT_VER` | `26.0.0` | 严格；`1.0.0` = 放行 sing-box 系客户端（Karing）；`""`（空）= 不写字段 = 完全不检查 |
| `XRAY_ADDR` | 自动识别 | 客户端链接里的地址（默认自动识别公网 IPv4；self 模式默认用域名） |
| `XRAY_VERSION` | 脚本钉的版本 | 核心版本：填版本号，或 `latest` 查 GitHub 最新版；装过的版本记入 state，重跑保持不降级 |
| `XRAY_DEST_HOST` | `files.pythonhosted.org` | external 模式换 dest（须过 TLS1.3 / X25519 / h2） |
| `XRAY_DEST_MODE` | `external` | `external`、`self` 或 `both` |
| `XRAY_AUTO_CERT` | `1` | self/both 缺证书时自动签发（含自动装 acme.sh）；`0` = 不签、直接报错 |
| `XRAY_FALLBACK` | `python` | self/both 回落站实现：`nginx` = 独立 nginx 实例（原生 h2、生产级并发、更像真站）；选择记入 state，重跑可不带 |
| `XRAY_DOMAIN` | — | self 模式的域名（必填）；external 模式下给 Hy2 用域名证书时也填它 |
| `XRAY_HY2` | state 记录/关 | `on` = 叠加 Hysteria2 入站（UDP）；`off` = 关掉（密码保留在 state，重开链接不变） |
| `XRAY_HY2_PORT` | `8443` | Hy2 的 UDP 监听端口 |
| `XRAY_HY2_SNI` | `www.bing.com` | 自签 Hy2 证书的 SNI（用域名证书时忽略） |
| `XRAY_HY2_CERT`/`XRAY_HY2_KEY` | — | Hy2 显式证书路径（须成对给出） |
| `XRAY_HY2_HOP` | state 记录/关 | `on` = Hy2 端口跳跃（iptables REDIRECT 整段 UDP → 监听口，v1.9 起）；选择记入 state，也可用 xr 菜单第 12 项切换 |
| `XRAY_HY2_HOP_PORTS` | state 记录/首次开启随机生成 | 跳跃端口范围（`起-止`，最多 20000 个口）；不指定时 v1.9.1 起随机生成 8192 口段（10000–32766）并记入 state，之后不变；填 `random`（或 xr 菜单第 13 项）= 本次重新生成一段新的随机段替换旧段（v1.9.2） |
| `XRAY_HY2_HOP_INTERVAL` | state 记录/`30` | 客户端跳跃间隔（秒，5–3600），写进订阅的 hop-interval；记入 state |
| `XRAY_SUB` | 关 | `on` = 本次运行开启订阅托管（self/both；token 首次生成后记入 state，之后用 xr 菜单第 10 项管理） |
| `XRAY_NET_TUNE` | state 记录/开 | `on`/`off` = 内核网络调优（BBR + fq + 32 MiB 缓冲等，见「网络调优」节；选择记入 state，也可用 xr 菜单第 11 项切换） |
| `XRAY_NET_TUNE_BUF` | state 记录/32 | 缓冲上限（MiB，整数 4–1024）：同时决定 rmem/wmem 上限与 tcp_rmem/tcp_wmem 第三段；选择记入 state |

示例：换端口 + 放行 Karing：

```bash
sudo XRAY_PORT=8443 XRAY_MIN_CLIENT_VER=1.0.0 bash xray-setup.sh
```

## 管理

```bash
sudo bash xray-setup.sh --print-link  # 查看链接
sudo bash xray-setup.sh --sub-url     # 查看订阅 URL（开启订阅托管后）
systemctl status xray-reality         # 状态
journalctl -u xray-reality -n 50      # 日志
sudo bash xray-setup.sh --uninstall   # 卸载（只删本包的服务/配置/二进制）
```

## 注意事项

- 云厂商面板的安全组仍要手动放行 TCP 监听端口（脚本管不了云端）；本机 ufw 已启用时，脚本会自动放行监听端口。自动签发证书时另需云面板放行 TCP 80。
- 服务带内存帽子（GOMEMLIMIT=80MiB + GOGC=50，与机队调优口径一致）。
- 客户端导入链接时 fingerprint 必须 chrome、flow 必须 xtls-rprx-vision，链接里已带好，原样导入 v2rayN / v2rayNG（Xray 内核）即可；默认严格模式下 Karing（sing-box 内核）连不上，是预期行为，不是装坏了。
- 链接含完整凭据，不要公开转发。

## 本地验证记录（交付前已实测）

- bash -n 语法通过；用官方 v26.10.31 二进制对脚本生成的 external/self 两种配置跑 `xray run -test` 均 OK；重跑复用凭据验证通过。
- 用脚本模板配置实机起服务端+客户端对连：REALITY 握手完成、经隧道成功取回数据（沙箱环境公网目标因假 IP DNS 不可达，只验了本地目标，隧道与握手本身无问题）。
- v1.1 复验：脚本生成的严格配置（minClientVer 26.0.0）+ 最新 Xray 客户端（26.10.31）实连通过、经隧道取回数据。
- v1.2 复验：both 模式生成的双入站配置过 `xray run -test`；两个入站分别用对应客户端实连，均经隧道取回数据；external/self 单模式回归正常、both 重跑复用凭据。
- v1.3 复验：无证书环境下自动签发全流程跑通（用 acme.sh 替身模拟签发与 install-cert：证书落入配置目录、回落站指向新证书、续期钩子登记成功），该路径实连经隧道取回数据；`XRAY_AUTO_CERT=0` 时恢复为直接报错；external/both 回归正常。（真实 LE 签发需域名解析指向目标机，沙箱无法代验，首次实机签发留意脚本输出。）
- v1.3.1 复验：回落站新旧实现 A/B 并发测试（60 并发请求 + 20 个垃圾连接混入）本地均 60/60 通过——回环握手太快，复现不了广域网高延迟下旧实现串行握手的排队问题；本版属预防性加固，不是已实锤的故障修复。注：回落站 ALPN 首选 h2（为像真站），用 curl 探活须加 `--http1.1`，直接 curl 会因 h2 帧不匹配返回 000，那是探针假象、不是回落站故障。
- v1.5 复验：默认钉版真实下载+哈希校验通过；`XRAY_VERSION=latest` 实查 GitHub API 解析出最新版（当时为 26.10.31）并完成安装；state 读回双向验证——把 CORE_VERSION 人为改成 99.0.0 后重跑，脚本确实按 99.0.0 去下载（证明读回生效、不会降级回钉版），回落站 FALLBACK=nginx 读回同样验证通过。此读回在 v1.4 因 subshell 写法失效（选择记不住、靠每次带参数掩盖），v1.5 修复并在此留档。
- v1.4 复验：nginx 模式 dry-run（self/both）产物正确（独立实例 unit、nginx 1.24 走 `listen ... ssl http2` 分支、state 记录 FALLBACK=nginx）；生成的 nginx 实例实起验证：HTTP/2 与 HTTP/1.1 均 200、60 并发+垃圾连接混入 60/60；`xr` 菜单实测渲染与状态/链接/切换项正常。联调中发现并修复一个真 bug：安装器 umask 077 使 webroot 目录 700、文件 600，nginx 的 nobody worker 读不到会 404——nginx 分支现显式放开目录穿越与 webroot 读权限（state/私钥仍 600）。REALITY 全链路在沙箱只验到“服务端认证通过并发出 egress 拨号”一步：沙箱出口网关会 reset 直连（python 回落站 A/B 同样如此），完整取数未在沙箱复现，以实机为准。
- v1.6 复验（Hy2）：字段口径以 v26.10.31 官方源码为准（`infra/conf/hysteria.go`、`transport_security.go`）。助手 VM 出站 UDP 被系统级禁止（sendto: operation not permitted），回环 E2E 改在用户 Mac 上用官方 macOS 版 26.10.31（.dgst 哈希已验）实测四象限：正确 auth+obfs+pin → 经隧道取回公网页面；错 obfs / 错 auth / 错 pin → 全部被拒。过程中两个坑已写进上文专节：`--noproxy '*'` 会让 curl 绕过显式 socks 代理（假阳性教训）；26.x freedom 默认拦截内网目标（测试目标须用公网地址）。脚本侧 dry-run 全过：external+Hy2（自签+pin 链接）、external+Hy2+域名、self+Hy2、both+Hy2、关 Hy2（密码保留）、重跑复用、菜单渲染与第 8 项开关行、核心版本门（26.3.13 被拒）、证书成对校验；生成配置均过真二进制 `xray run -test`。Hy2 生成的入站 JSON 与 Mac 实测通过的配置逐字段一致。
- v1.7 复验（订阅托管）：用脚本函数段 + 伪造 state（self 模式、Hy2 开、域名证书）拼测试台驱动真实 `xr` 菜单第 10 项，全生命周期通过：生成（token 落 state、文件 644/目录 755）→ 重置（旧 token 目录删除、新 URL 生效）→ 关闭（目录删除、state 清空）→ 再生成。产物核对：v2ray.txt 解码得 VLESS/Hy2/AnyTLS 三条链接（AnyTLS 密码与端口正确读自伪造的 sing-box 配置）；clash.yaml 过官方 Mihomo v1.19.34 `mihomo -t` 自检；`--sub-url` 输出与 state 中 token 一致。（回落站对外可达性此前已在 US1 实机验证，本版未重复实机验证。）
- v1.8 复验（网络调优）：bash -n 通过；沙箱 dry-run（XRAY_ROOT_PREFIX + 官方 26.10.31 二进制）五段状态机全过：全新安装默认开（调优文件落盘、state `NET_TUNE=on`）→ `XRAY_NET_TUNE=off`（文件删除、state=off）→ 不带参数重跑保持 off → `=on` 恢复 → 不带参数重跑保持 on；全程凭据复用不变。`xr` 菜单渲染含 `tune:` 状态与第 11 项开关；`--uninstall` 在 dry-run 前缀下连调优文件一并清掉。联调中发现并修复一个真 bug：凭据段的 `load_state` 会把已解析的 `NET_TUNE` 覆盖回 state 旧值、导致 off 写不进 state——已在 load_state 后按显式 env 重新收口。注意：实机 `sysctl -p` 生效与 `tc qdisc replace` 这一步沙箱 dry-run 按设计跳过（前缀模式不碰宿主机内核），首次实机运行留意脚本打印的 `Network tuning on: congestion=bbr, rmem_max=33554432, wmem_max=33554432` 一行。
- v1.8.1 复验（缓冲可调）：dry-run 五段全过：默认（文件 33554432、state `NET_TUNE_BUF=32`）→ `XRAY_NET_TUNE_BUF=16`（文件 16777216、state=16）→ 不带参数重跑保持 16 → 改 64（文件 67108864、state=64）→ 非法值 `abc` 与越界值 `2` 均在写任何文件前报错退出。凭据全程复用不变。
- v1.9.4 复验（端口选择/切换）：bash -n 通过；dry-run（XRAY_ROOT_PREFIX + 官方二进制）全过：新装 `XRAY_PORT=2053`（config/state/链接均为 2053）→ 不带参数重跑保持 2053 → `XRAY_PORT=443` 切换且 UUID 不变 → 非法值 0/65536/abc/-1 报错且 state 不动；both 模式主口选 8443 时 self 自动避让 8444、订阅 URL 与 clash.yaml/v2ray.txt 端口跟随，显式同号报错；self 选 10443 报错；self 443→2053 切换后订阅 URL 与节点端口同步变 2053，Hy2 UDP 443 与 VLESS TCP 443 共存正常；`xr` 菜单第 14 项实测切换 443→2053、非法输入回菜单不动现状；交互新装（pty）选自定义 2083 生效；占用检测用伪造 ss 单测：sshd 占 443 明确报错、本服务记录口放行、他人 xray 占口拒绝。生成配置过真二进制 `xray run -test`。
- v1.9.5 复验（随机端口）：bash -n 通过；dry-run 全过：新装 `XRAY_PORT=random` 抽中高位口落 state 为数字（config/链接同口、state 无 random 字样、打印伪装性提醒）→ 不带参数重跑保持不重抽、UUID 不变 → 再 `XRAY_PORT=random` 换新口且 UUID 不变；both 模式主/self 同跑 random 两口都在 20000–32766 且不撞、订阅跟随 self 口、重跑保持、单独 `XRAY_SELF_PORT=random` 只换 self；Hy2 跳跃段设 20000–32000 时抽中口落在段外；伪造 ss 全段占用时 100 次重抽后报错且 state 不动，ss 报 20000–30999 占用时抽中口 ≥31000（重抽避让生效）；`xr` 菜单第 14 项输 `r` 实测抽口→确认→切换、UUID 不变；交互新装（pty）选 3 生效。生成配置过真二进制 `xray run -test`。未碰真实 VPS。
