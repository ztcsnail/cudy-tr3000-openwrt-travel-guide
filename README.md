# Cudy TR3000 (256MB) 出差便携路由实战指南

一套面向**出差便携 + 双机场流量包容灾 + 远程直连家里 NAS + 避坑防偷跑流量**的完整 OpenWrt 实战配置与经验沉淀。

> **硬件环境**：Cudy TR3000 **256MB Flash V1.0**（MediaTek MT7981BA / 512MB RAM / 256MB NAND）  
> **系统架构**：原版 OpenWrt `24.10.8` + `Nikki`（Mihomo 内核）+ `Tailscale` + `Travelmate`

---

## 一、整体架构与核心亮点

1. **无需刷第三方 U-Boot**：256MB 闪存版原生 `/overlay` 可用空间高达 ~188MB，装完 Nikki、离线 GeoIP/GeoSite 规则库、Zashboard 面板与 Tailscale 后仍剩 100MB+，直接走官方过渡固件两步网页/SSH 直刷，零变砖风险。
2. **双机场不限时流量包容灾**：用 Mihomo `proxy-providers` 合并主/备两个机场，默认 `fallback` 优先主机场自动测速，主机场全挂自动无缝切备用机场，按 24h 自动同步流量余额与节点。
3. **防系统升级偷跑流量包**：显式放行 macOS / iOS / App Store 与 Windows Update 全套大流量下载域名直连，避免一次系统更新烧掉十几 GB 流量包。
4. **国内小众网站与企业官网不误伤**：规则底部使用 `GEOIP,CN,DIRECT`（**去掉 `no-resolve`**），确保未收录在 `geosite:cn` 里的国内企业官网、招标网、政府采购网、OA 系统自动查中国 IP 直连，不被海外节点防火墙拦截。
5. **港美股券商独立海外分流**：长桥、富途/moomoo、盈立、盈透（含中国区交易网关 `ibllc.com.cn` / `ibkr.com.cn`）独立走稳定香港出口，彻底移除 `DIRECT` 回落路径，避免风控与频繁跳 IP 掉线。
6. **家里群晖 DDNS 零绕路直连**：在路由器 `hosts` 中将群晖 DDNS 域名直接映射到群晖的 Tailscale 固定 IP，在家/出差均走 Tailscale 加密直连，彻底解决国内 DoH 对 `.myds.me` 的 `SERVFAIL`、NAT 回环、酒店封 5001 端口，且 HTTPS 证书全绿有效。
7. **出差酒店 Wi-Fi / 手机热点自动中继**：通过 `Travelmate` 预存家里 Wi-Fi 与手机热点（2.4G/5G 双频），在家连主路由、出门自动连手机热点，住酒店 3 步扫码中继。
8. **Mac 防双层代理套娃**：配合轻量 `LaunchAgent` 脚本，通过**网关 IP + 路由器 MAC 双重校验**，连上便携路由自动关闭 Mac 本机 Clash 系统代理，离开时检测本机代理端口存活后按原协议精确还原。

---

## 二、两步安全刷机（256MB 版专用）

> **⚠️ 铁律**：严禁将 128MB 版固件刷入 256MB 版机器（反之亦然）。2025 年 11 月后生产的新批次请务必核对 Cudy 官方最新的 256MB 过渡固件。

### 1. 刷入官方 256MB 过渡固件
- 从 Cudy 官方支持页 / OpenWrt 过渡固件目录下载 **`TR3000 256MB Flash V1`** 专用过渡包（`cudy_tr3000-256mb-v1-sysupgrade.bin`）。
- 电脑网线接路由器 **LAN 口**，登录原厂后台（`192.168.10.1`），进入 **高级设置 → 固件升级**，上传过渡固件并确认刷写。
- 重启后进入临时 OpenWrt 环境（`192.168.1.1`）。

### 2. 备份关键分区 & 刷入定制 OpenWrt 24.10.x
- 建议先 SSH 连上 `root@192.168.1.1` 备份原厂无线校准分区 `Factory`（`mtd2`）和引导分区 `FIP`（`mtd4`）：
  ```sh
  dd if=/dev/mtd2 of=/tmp/mtd2_Factory.bin
  dd if=/dev/mtd4 of=/tmp/mtd4_FIP.bin
  ```
- 前往 [OpenWrt Firmware Selector](https://firmware-selector.openwrt.org/)，选择 **`Cudy TR3000 256MB v1`**（`24.10.x` 稳定版），在自定义软件包中追加：
  ```text
  luci-i18n-base-zh-cn luci-app-travelmate luci-i18n-travelmate-zh-cn luci-app-ttyd luci-i18n-ttyd-zh-cn curl
  ```
- 构建下载 `sysupgrade.bin`，校验 SHA256 与 `sysupgrade -T` 后执行干净刷入：
  ```sh
  sysupgrade -n /tmp/sysupgrade.bin
  ```

### 3. 出差必做基础初始化
- **修改 LAN 网段**：改为冷门网段如 **`192.168.88.1`**，避免与酒店常见的 `192.168.1.x` / `192.168.0.x` 冲突。
- **时区与国内 NTP**：设为 `Asia/Shanghai` (`CST-8`)，NTP 优先配置 `ntp.aliyun.com`、`ntp.tencent.com`，确保冷启动联网秒校时（防止 HTTPS/代理证书校验失败）。
- **管理面加固**：平时不需要网页终端时，停止并禁用 `ttyd` 开机自启（`/etc/init.d/ttyd stop && /etc/init.d/ttyd disable`）。

---

## 三、核心组件部署要点

### 1. Nikki（Mihomo 透明代理）+ 离线规则库 + Zashboard
- 从 `nikkinikki-org/OpenWrt-nikki` 下载对应 `aarch64_cortex-a53-openwrt-24.10` 的 `.ipk` 包（`mihomo-meta` + `nikki` + `luci-app-nikki` + `luci-i18n-nikki-zh-cn`）及官方源依赖（`yq`、`ip-full`、`kmod-tun`、`kmod-nft-socket`、`kmod-nft-tproxy`、`kmod-inet-diag`、`kmod-dummy`）。
- **强烈建议预置离线规则库与面板**到 `/etc/nikki/run/`：
  - `geoip.metadb`、`geosite.dat`、`geoip.dat`、`Country.mmdb`（防止出差连酒店网时直连 GitHub 失败导致 Nikki 无法启动）
  - `ui/`（解压 Zashboard `gh-pages.zip`）
- 启用 Nikki 的 `proxy-server-nameserver`（指向阿里 DoH），避免机场节点域名解析与海外 DoH 产生循环依赖死锁。
- 完整双机场合并配置模板见：[configs/merged-dual.example.yaml](./configs/merged-dual.example.yaml)。

### 2. Tailscale（无感直连家里 NAS）
- 安装官方源 `tailscale`，启用开机自启，并将 `tailscale0` 建为 `proto='none'` 接口，在防火墙中配置 `lan ↔ tailscale` 双向转发与 `masq='1'`。
- 启动绑定（注意加上 `--accept-dns=false` 避免覆盖路由器本机 DNS）：
  ```sh
  tailscale up --accept-routes --accept-dns=false --hostname=cudy-tr3000
  ```
- **与 Nikki 共存**：Nikki 默认已将 `services/tailscale` 与 `100.64.0.0/10` 排除在透明代理之外，两者互不冲突。

### 3. Travelmate（无线中继与手机热点）
- 新建 DHCP 接口 `trm_wwan` 并划入 `wan` 防火墙区域（严禁桥接进 `br-lan`）。
- 将 `radio0`（2.4G）信道设为 `auto`，但 **`radio1`（5G）切勿设为 `auto`**，建议设为**非 DFS 信道（如 `149` 或 `36`）**——否则未连接上游时可能自动落入 52~144 DFS 雷达信道，导致扫描报 `Resource busy (-16)` 扫不出酒店 5G 信号（实际关联上游 5G 时 STA 仍会自动跟随上游信道）。
- 建议将 `travelmate.global.trm_minquality` 设为 **`45`**（默认 35 偏低，容易连上酒店走廊远处 `-80 dBm` 的弱信号 AP 导致反复断流）；在大型连锁酒店中，**2.4G 收酒店网 + 5G 给自己设备发 Wi-Fi（异频中继）**往往最稳不掉线，若要切 5G 提速建议锁定房门口信号最强 AP 的 BSSID。
- 在 `/etc/config/wireless` 添加 `mode='sta'`（`network='trm_wwan'`，`disabled='1'`），同时**必须在 `/etc/config/travelmate` 注册对应的 `config uplink` 段**，Travelmate 2.2.x 才会接管自动连接。
- 手机热点建议同时预存 `radio0`（2.4G，iPhone 开启「最大兼容性」）和 `radio1`（5G）两条，出差无论是否开最大兼容性都能自动秒连。

### 4. Mac 自动防双层代理脚本
- 详见：[scripts/tr3000-auto-proxy.example.sh](./scripts/tr3000-auto-proxy.example.sh) 与 [scripts/com.user.tr3000-auto-proxy.example.plist](./scripts/com.user.tr3000-auto-proxy.example.plist)。
- **关键机制**：同时接管 **macOS Wi-Fi 系统代理开关**（管浏览器/桌面 App）、**Clash Verge 运行模式（`rule ↔ direct`）**（管终端里读 `HTTP_PROXY=127.0.0.1:7897` 的 `agy / codex / claude` 等 CLI 工具）以及 **Mac 本机 Tailscale（`up ↔ down`）**（连上便携路由自动休眠并走路由器端 Tailscale 直连 NAS，离开后以无参 `tailscale up` 自动恢复且保留所有原有偏好），彻底杜绝双层代理套娃与 Tailscale 转圈冲突。
- iPhone / iPad 推荐使用下方 **第 6 节的 Shadowrocket 原生按需连接（On Demand）**，无需快捷指令即可系统级无感切换。

### 5. 随身 2.4G 智能硬件（如小智 AI / ESP32 设备）免重复配网
- ESP32 类硬件通常**仅支持 2.4GHz Wi-Fi 且偏爱 WPA2-PSK**，建议将便携路由的 2.4GHz（如 `MyTravel_2.4G`）与 5GHz（如 `MyTravel`）分开命名，2.4GHz 加密保持 `psk2`（WPA2-PSK）。
- 在家提前让小智进入配网模式（开机亮屏连接 Wi-Fi 的 3~5 秒内短按 BOOT 键），连接其配网热点（`Xiaozhi-XXXX`，`http://192.168.4.1`）写入便携路由的 2.4GHz SSID 与密码并重启。
- 配好后出差到任何酒店，只要便携路由通电联网，小智开机即可**全自动重连，无需每次重新配网**；国内官方语音服务自动直连，若对接海外大模型也可直接通过路由器透明代理访问。

### 6. iPhone 小火箭（Shadowrocket）原生按需断开（防套娃代理 & 省电）
手机连着已配置科学上网的便携路由器时，若继续开着小火箭会形成**双层套娃代理**（变慢、耗电、分流打架）。使用小火箭原生「按需求连接（On Demand）」即可实现**连便携路由自动断开、出门切 5G 或连普通 Wi-Fi 自动接管**（以下以 iOS + Shadowrocket 常见版本界面为例）：
1. 打开 **Shadowrocket → 设置（Settings）→ 按需求连接（On Demand）**；
2. **始终开启（Always On）** 保持 **关闭**，打开 **按需求连接（On Demand）** 总开关；
3. 在 **按需求规则（On Demand Rules）** 中按**从上到下**顺序添加规则（断开规则必须在上面）：
   - **规则 1（便携路由 5G Wi-Fi）**：操作选 **断开连接（Disconnect）** → 接口选 **Wi-Fi** → SSID 填便携路由 5G 名称（如 `MyTravel`，严格区分大小写与下划线，前后勿留空格）；
   - **规则 2（如 2.4G 不同名，单独新建一条）**：操作选 **断开连接（Disconnect）** → 接口选 **Wi-Fi** → SSID 填 2.4G 名称（如 `MyTravel_2.4G`，**切勿把两个名字用逗号拼在同一行**）；
   - **规则 3（兜底自动重连）**：操作选 **连接（Connect）** → 接口选 **任意（Any）** → SSID **留空**；
4. 改完后回小火箭首页把顶部开关 **关掉再重新打开一次**，确保新规则同步写入 iOS 系统 VPN 配置；按以下双向场景验证生效：
   - 连便携路由 5GHz / 2.4GHz → VPN 自动断开；
   - 切 5G 蜂窝网络 / 普通家庭 Wi-Fi → VPN 自动连接。

> **说明**：在**确认切 5G / 普通 Wi-Fi 能正常自动重连**的前提下，当手机正连着被排除的便携路由 Wi-Fi 时，如果手动点小火箭开关，系统会按规则立刻拦截并提示“打开失败 / 重置”——这属于可忽略的正常拦截，无需点重置；若在 5G 或普通 Wi-Fi 下也报连接失败，则先检查首页所选节点是否有效，必要时再重置/重建系统 VPN 描述文件。

### 7. 上游 IPv6 自动检测与 Nikki 开关（改善国内银行/双栈 App 卡顿）
- 详见：[scripts/nikki-ipv6-auto.sh](./scripts/nikki-ipv6-auto.sh) 与 [scripts/99-nikki-ipv6-auto](./scripts/99-nikki-ipv6-auto)。
- **痛点**：酒店/公司/家庭上游网络往往没有公网 IPv6，但 Nikki 默认开启 `ipv6: true` 与 `dns.ipv6: true`，导致邮储银行、工行、DeepSeek 等支持双栈的国内 App 反复尝试拨 IPv6 报 `connect: network is unreachable`，超时后再回退 IPv4，打开明显卡顿。
- **部署与验证**：
  ```sh
  mkdir -p /usr/local/bin
  # 确认固件已包含必要命令
  command -v ip uci flock
  # 上传 scripts/nikki-ipv6-auto.sh 至 /usr/local/bin/nikki-ipv6-auto.sh
  # 上传 scripts/99-nikki-ipv6-auto 至 /etc/hotplug.d/iface/99-nikki-ipv6-auto
  chmod +x /usr/local/bin/nikki-ipv6-auto.sh /etc/hotplug.d/iface/99-nikki-ipv6-auto
  /usr/local/bin/nikki-ipv6-auto.sh --no-delay --dry-run
  /usr/local/bin/nikki-ipv6-auto.sh --no-delay
  ```
- **工作机制**：每次上游网卡状态变化时（延迟 3 秒检查，通过 `flock` 互斥执行），依据默认 IPv6 路由所在**同一出口网卡**是否具备有效公网单播 IPv6 地址（`2000::/3`，排除 `tentative/dadfailed/deprecated` 及内网/Tailscale/Nikki 接口）进行判断；有则自动开启 `nikki.mixin.ipv6 / dns_ipv6 / proxy.ipv6_proxy`，无则自动关闭并重载。状态未变时幂等跳过以减少不必要的重载；若 UCI 写入或重载失败会记录失败标记，待下次热插拔事件或手动执行时自动重试。

---

## 四、真实踩坑避坑清单（核心经验）

| 踩坑现象 | 真正原因 | 最终解法 |
|---|---|---|
| 某国内企业官网打不开（TLS RST） | 模板写了 `GEOIP,CN,DIRECT,no-resolve`，跳过 IP 归属地判断导致未收录在 `geosite:cn` 的国内 `.com` 站掉进海外节点被国内防火墙拦截 | **去掉 `no-resolve`**，改为 `GEOIP,CN,DIRECT` |
| 海外网站首次打开固定卡顿 5~6 秒 | 去掉 `no-resolve` 后，海外域名触发本地反查并命中直连 `1.1.1.1 / 8.8.8.8` DoH，国内直连超时 5 秒 | 关闭直连海外 DoH 策略，并在 `GEOIP,CN` 之前加 `GEOSITE,geolocation-!cn` 让海外域名直接走节点远程解析 |
| 群晖公网 DDNS（`.myds.me:5001`）打不开 | 国内 DoH 解析 `.myds.me` 返回 `SERVFAIL`，且内网二级路由易触发 NAT 回环 | 在 Nikki `hosts` 中将 DDNS 域名直接映射到群晖的 Tailscale 固定 IP，并加入 `fake-ip-filter` |
| 路由器本机 `curl` 域名超时（客户端正常） | `tailscale up` 默认接管了路由器本机 `/etc/resolv.conf` | 执行 `tailscale set --accept-dns=false` |
| Mac 切到便携路由 Wi-Fi 后假断网 | 本机 Clash Verge 与路由器 Nikki 双层 Fake-IP 套娃冲突 | 部署按网关 IP+MAC 识别的自动开关系统代理脚本 |
| 关了 Mac 系统代理后，终端里的 AI CLI（如 AGY/Codex/Claude）跑长任务仍老掉线 | 命令行工具读 `HTTP_PROXY=127.0.0.1:7897` 环境变量，不看系统代理开关，仍在绕回本机 Clash 走双层套娃 | 自动脚本连上便携路由时同步调用 Clash Verge Unix Socket 将本机模式切为 `direct`，离开时自动恢复 `rule` |
| 港美股券商偶发风控或漏走直连 | 遗漏 `ibllc.com.cn` / `ibkr.com.cn` / `usmart.sg`，且策略组间接含 `DIRECT` 或自动测速频繁跳 IP | 建独立券商组、移除 `DIRECT`、默认固定香港 `fallback` 出口、补齐中国区交易网关 |
| 系统升级偷跑几十 GB 流量包 | 默认 `apple-cn` 未显式覆盖全部 Apple/Microsoft 更新 CDN 域名 | 显式放行 `cdn-apple.com`、`swdownload/oscdn/osrecovery.apple.com`、`delivery.mp.microsoft.com` 等 |
| 酒店 Wi-Fi 弹不出登录认证页 | 透明代理 + Fake-IP 劫持了 Captive Portal 探测 | 进后台临时关闭 Nikki → 浏览器打开 `http://neverssl.com` 认证 → 重新开启 Nikki |
| 手机能搜到酒店 5G Wi-Fi，但路由器 Travelmate 扫不出任何 5G 信号 | 5G（`radio1`）信道设为 `auto` 时，开机可能自动选中 52 等 DFS 雷达信道，MT7981 网卡在 DFS 信道下扫描会报 `Resource busy (-16)` | 将 `radio1` 信道改为非 DFS 信道（如 `149` 或 `36`），重启无线后即可正常扫出酒店 5G（实测切 5G 后酒店下载提速 3 倍） |
| 电脑和 iPhone 能上 Google，但安卓手机 Chrome 打不开 Google / YouTube 卡顿 | 安卓 Chrome 默认优先走 UDP 443（HTTP/3 QUIC），部分机场节点对 UDP 443 支持不佳导致卡死 | 在海外规则前增加 `AND,((NETWORK,UDP),(DST-PORT,443),(GEOSITE,geolocation-!cn)),REJECT` 强制回落 TCP 443，同时关闭安卓「私人 DNS」和 Chrome「安全 DNS」 |
| 国行安卓（如小米）Google Play 能打开商店，但下载/更新一直卡在 0% | Google Play 主商店走海外节点，但国行 GMS 校验/跳转域名 `services.googleapis.cn`、`google.cn`、`dl.google.com` 命中 `geosite:cn` 走了国内直连，两边出口地区不一致 | 在 `GEOSITE,cn,DIRECT` 之前将 `googleapis.cn`、`google.cn`、`dl.google.com`、`xn--ngstr-lra8j.com`、`gvt1/2/3.com` 统一指向海外代理，并清除 Google Play 商店缓存 |
| 酒店多 AP 同名 5G Wi-Fi 频繁掉线（几分钟断一次） | 路由器未锁定 BSSID 时容易漫游连到远处 `-80 dBm` 弱信号面板，且 5G 同频收发在弱信号下极易掉包重连 | 将 `travelmate.global.trm_minquality` 提高到 `45` 自动过滤弱信号 AP；追求极致稳定优先用 **2.4G 收 + 5G 发（异频中继）**，若用 5G 提速则锁定房门口最强 AP 的 BSSID |
| 手机充电器供电偶发重启 | 使用了 5V/1A（5W）老旧充电头 | 使用 5V/3A（15W）及以上 PD 充电头或充电宝 |
| 连上便携路由后 Mac 本机 Tailscale 一直转圈（`controlplane.tailscale.com: EOF`） | macOS Tailscale 网络扩展不走系统 HTTP 代理，直连路由器后撞上 Fake-IP 或国内直连阻断；而路由器本身已在线运行 Tailscale 负责 LAN→NAS 转发，电脑端同时开着属于多余冲突 | 在自动切换脚本中同步纳管本机 Tailscale（连便携路由自动 `tailscale down`，离开后无参 `tailscale up` 恢复并保留原偏好），同时将 `+.tailscale.com`、`+.tailscale.io` 加入路由器 `fake_ip_filters` |
| 晚高峰节点抽风后切换偏慢 | `health-check`（600s/900s）与 `url-test / fallback`（300s）测速间隔偏长，故障节点需等 5 分钟以上才切走 | 将 `health-check.interval` 缩短至 `180s`、各自动测速/容灾组 `interval` 缩短至 `120s`（保留 `tolerance: 50` 防频繁跳 IP） |
| AI CLI / Gemini / OpenAI / Claude 偶发 TLS 握手或连接中断 | 主分组自动测速可能切到不支持 AI 服务的香港 IP，或跨地区切节点瞬间打断长连接 | 新增独立 `🤖 AI 服务` 分组，按主备机场分池容灾（`主机场日本 → 美国 → 新加坡 → 备机场日本 → 美国 → 新加坡`，按名称排除香港与实验节点），并使用精准 AI 域名置于海外 QUIC 阻断之后、通用海外分流之前 |
| 手机连便携路由打开邮储银行、DeepSeek 等国内 App 明显变慢/转圈 | 上游宽带/酒店 Wi-Fi 无公网 IPv6，但 Nikki 开启了 `ipv6` 与 `dns_ipv6`，导致双栈 App 先拨 IPv6 报 `network is unreachable` 后再超时回退 IPv4 | 部署 [nikki-ipv6-auto.sh](./scripts/nikki-ipv6-auto.sh) + [99-nikki-ipv6-auto](./scripts/99-nikki-ipv6-auto) 热插拔脚本：依据上游默认 IPv6 路由与同接口公网地址自动开关 Nikki IPv6，显著改善因 IPv6 不可达导致的卡顿 |
| iPhone 小火箭配了 On Demand 却连便携路由不自动断开，或手点开关报“打开失败” | ① 将 2.4G/5G 两个 SSID 拼在同一栏或残留空格导致匹配失败；② 改完规则未回首页重开开关写入 iOS 系统 VPN；③ 在排除 Wi-Fi 下手点开关可能被系统按需规则直接拦截 | ① 每个 SSID 单独建一条 `Disconnect (Wi-Fi)` 规则并逐字核对；② 改完回首页关掉再重开一次，先确认切 5G / 普通 Wi-Fi 能正常自动重连；③ 仅当 5G 下仍连接异常时再排查节点或重建系统 VPN 描述文件 |

---

## 五、酒店出差极简操作口诀

1. **房间有网线**：直接插 TR3000 的 `2.5G WAN` 口，通电 30 秒全自动上网 + 科学上网 + 回家连 NAS。
2. **房间只有 Wi-Fi**：连便携路由 Wi-Fi → 进 `http://192.168.88.1` → **服务 → Travelmate → 无线站点 → 扫描** → 添加酒店 Wi-Fi。
3. **酒店弹窗认证**：临时关 Nikki → 访问 `http://neverssl.com` 点登录 → 重开 Nikki。
4. **应急兜底**：打开手机热点，路由器自动切过去，连后台都不用进。
