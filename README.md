<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/pic/logo-dark.png">
  <img src="docs/pic/logo.png" alt="Open-Box" height="72">
</picture>

> [!IMPORTANT]
> 本项目仅用于网络技术分享与产品的用户体验实践，方便访问存在地区限制的应用（如 AI、TikTok 等运营场景），以及方便跨境出海业务。**免费使用，不收费，也不接受任何捐赠。**

Open-Box 分两部分：**路由器端**装在路由器 / 主机上，是一体化透明代理——安装包内置纯静态 Go 面板、`sing-box` 与 `mihomo` 双内核以及完整 GeoSite / GeoIP 数据，安装后通过浏览器完成订阅、节点、分流、DNS、内核切换和防火墙设置，不需要手写配置文件；**客户端**是手机、电脑上的 Open-Box App，和家里的路由器端配对，在外面也按同一套规则分流。

**Open-Box 自有程序为闭源专有软件，并非开源项目。未经许可禁止复制传播自有代码、再分发及反编译。** 正常安装、离线使用、升级、备份和恢复允许；第三方开源组件保留原许可。详见 [LICENSE](LICENSE) 和 [版权范围](COPYRIGHT.md)。

**支持的平台与硬件要求**

路由器端（同一份安装包、同一条安装命令，脚本自己识别系统；**最低硬件要求：256 MB 内存、256 MB 可用存储空间**），见[路由器端](#路由器端)：

- **OpenWrt**（含 iStoreOS、ImmortalWrt 等衍生固件）：x86_64、aarch64；主路由或旁路由都行，带 LuCI 页面
- **Debian / Ubuntu**（需要 systemd；Ubuntu 24.04 验证过）：x86_64、aarch64；作为旁路由或只给本机用，没有 LuCI 和 dnsmasq 分流，见[安装](#安装)里的 Debian / Ubuntu 一节
- **Docker 旁路由**（Linux Docker Engine）：x86_64、aarch64；容器通过 macvlan / ipvlan L2 获取独立 LAN IP，支持一键安装、离线镜像和 `docker run`；新装默认端口 3036，升级保留原端口，见 [Docker 部署说明](docker/README.md)

客户端（Open-Box App，四个平台同一套界面和功能），见[客户端](#客户端)：

- **Android 手机**：Android 12 及以上、64 位 ARM，见[Android 客户端](#android-客户端)
- **macOS 电脑**：Apple 芯片（M1 及以后）、macOS 14 及以上，见[macOS 客户端](#macos-客户端)
- **Windows 电脑**：Windows 10 / 11 64 位，见[Windows 客户端](#windows-客户端)
- **Linux 电脑**：Ubuntu 22.04 / 24.04、Debian 12，64 位 x86，见[Linux 客户端](#linux-客户端)

## 使用说明视频

来自[安格视界 YouTube 频道](https://www.youtube.com/@Ange-Digital-Life/videos?hl=zh-CN)的操作演示，按发布先后。点链接会在当前页面打开，建议**右键「在新标签页中打开」**（或按住 Ctrl / ⌘ 再点）：

1. [最新软路由代理 Open-Box 发布！全图形极简配置，超越 OpenClash/Nikki/Passwall + SubStore + Zashboard？](https://youtu.be/G_7AmjfSRQ8)
2. [集成 ADGuard Home + 故障转移 + 解决 Google Play 无法下载，Open-Box 更新了啥？](https://youtu.be/fczlXs2t5tI)
3. [魔改 Sing-Box 1.14 内核，直连提速 200%！等同 Dae 性能，绝无 DNS 泄露 + 链式代理，Open-Box 完整体来了！](https://youtu.be/5_Z9d2zyzAw)
4. [Open-Box 客户端 Android 来啦！真一键配置 + 完美分流，绝无DNS泄露，是时候卸载 Karing/ClashMi 等其他代理 App 了](https://youtu.be/NVUssX8ILxE)
5. [Windows/macOS 来了，Open-Box 客户端，真一键配置 + 完美分流，绝无DNS泄露，生产力平台哪能缺席？](https://youtu.be/A1yFmwQLES4)
6. [Open-Box 客户端 Liunx 版上线，支持 Ubuntu/Debian，真一键配置，Android 端解决Google Play 下载问题/Geimini无网络问题，iOS 更新预告！](https://youtu.be/DfNwBbd3ECQ)
7. [网速提升10倍！ 提前杀死比赛？Open-Box 重构 负载均衡 + 带宽择优，Youtube 双 8K60帧无压](https://youtu.be/qQhOoUOWe70)
8. [之前更快，现在更稳！ 延时 x 带宽 x 抖动 + 业务择优 的  Open-Box 的大更新](https://youtu.be/_Y2VeP4fYkk)
9. [Sing-Box + Mihomo 双核引擎，Open-Box 自我进化，性能拔尖，内存骤降！](https://youtu.be/m4JrFPYdEMk)
10. [AnGe-Panel v2.78 开放生态：对接 Open-Box + AI 智能管理书签 + OIDC 登录 + 批量修改 + 插件上架 Chrome 商店](https://youtu.be/VuIoetkET88)
11. [Open-Box 超级大招：云浏览器排错，终结分流混乱！极致的性能+内存优化，链式代理，Sing-Box & Mihomo 双核更新！](https://youtu.be/2snruD0xVT8)

## 推荐服务

- 优惠购买 AI 接口、机场、VPS、住宅 IP：[**安格超市**](https://blog.angeworld.cc/market)
- 住宅 IP：[**TOPIP**](https://topip.sbs)（https://topip.sbs）
- 导航面板：[**AnGe-Panel**](https://panel.angeworld.cc/)
- 按需付费 AI 服务：[**OPENDOOR**](https://ai.opendoor.sbs/)

## 路由器端

装在路由器 / 主机上的 Open-Box：浏览器里的面板加 `sing-box` / `mihomo` 双内核，给局域网里的设备分流。

### 界面

**概览**：硬件负载（CPU 总负载与各核心、内存与 Open-Box 占用）、网络状态（四个测试站点的延时柱状走势、连接数 / 活跃终端 / 进出站速率与流量实时曲线）、域名过滤统计和按月流量洞察都在一页上；左侧栏同步显示当前运行的内核与实时资源占用。

![面板概览](docs/pic/router-overview.webp)

**节点评分**：在概览页按订阅汇总近 24 小时的综合评分、自适应宽度评分柱状历史、可用率、延时 / 抖动与下载带宽，展开订阅即可对齐查看每个节点的评分与状态；评分历史持久化保存，重命名、重启或修改订阅不丢记录。

![节点评分](docs/pic/router-quality.webp)

**业务优选**：汇总各策略组近 60 分钟的可靠性改选与性能改选次数，展开有记录的分组可查看最近 10 次改选明细（终端、目标分流与策略链、目标、原节点 → 新节点、更换原因与时间）。

![业务优选](docs/pic/router-business.webp)

**代理 · 策略**：每个目标分流一张卡片，直接看到当前完整策略链（含链式代理前置链路）、节点健康状态圆点与延时。点击节点组预览小点可直接展开对应节点组；展开列表接近可见区域时再按需加载，并保留展开状态。

![代理页策略页签](docs/pic/router-proxies-policies.webp)

**策略穿透**：展开策略后，通过穿透视图可逐层查看目标分流、各类型节点组（自动优选 / 手动选择 / 故障转移 / 负载均衡）及下级节点的延时与综合评分。

![策略穿透](docs/pic/router-proxies-penetration.webp)

**节点悬浮窗 · 解锁检测**：悬停或点击节点延时 / 评分胶囊可打开「延时、带宽、评分、解锁、节点、风险」6 页签悬浮窗，一屏查看 6 项流媒体（TikTok、Amazon Prime、Disney+、Netflix、HBO MAX、4GTV）与 6 项 AI（ChatGPT、Claude、Gemini、Copilot、Grok、Dola）的地区与解锁状态，同时查看最近 10 次评分时间线与 IP 风险评估。

![节点解锁检测](docs/pic/router-proxies-unlock.webp)

**连接 · 路由**：侧边栏将「路由」「连接」「日志」整合为「连接」工作区（连接与日志行同步展示终端、实际策略链和节点延时评分胶囊）。在「路由」页输入域名可对比左侧「规则路由」推算与右侧「真实路由」实测结果，并可一键进入「改分流」。
「模拟终端」会在 LAN 网桥上临时挂一个带独立 MAC 的虚拟网口，像一台真实设备那样从入口进入路由器。ESXi 等虚拟化平台要把端口组安全策略的「混杂模式」设为接受，否则虚拟终端建不起来（面板会提示，不会悄悄退回内核诊断）。

![连接与路由调试](docs/pic/router-route-test.webp)

**订阅管理**：支持「订阅」「登录」「节点」三种接入方式，一览各订阅的综合评分、节点健康预览、自动更新计划、套餐流量与到期时间；支持每条订阅独立配置「官网直连」「订阅链接直连」「节点直连」与按单条链接暂停；顶部「订阅分享」区域可展开或收起，支持二维码、复制、刷新和启停。

![订阅管理](docs/pic/router-settings-subscriptions.webp)

**出站节点**：自动优选、手动选择、故障转移和负载均衡组可按需混排；动态组支持限定所属订阅，按逗号关键词进行 OR（命中任一）/ AND（全部命中）匹配及排除关键词。

**节点评分与业务优选（路由器端）**：自动优选、故障转移（自动页签）和负载均衡可按组开启「节点评分」和「业务优选」，始终先排除故障及尚未确认恢复的节点。节点评分综合延时、抖动、可用率与下载带宽（权重可在后端拖拽自定义），带宽测试周期（支持小时与多日周期及每日启动时刻）和单次下载上限在后端统一设置，默认 2 小时、64 MB；同一实际节点跨订阅与分组共用测试记录，并显示预计每日流量。业务优选会参考同一目标的真实 TCP 连接表现执行可靠性逃生与性能优选。点击开关旁的问号查看当前模式的选择规则和例子。客户端不启用节点评分或下载测速；节点分流仍由路由器执行自身策略。

![出站节点](docs/pic/router-settings-groups.webp)

**目标分流**：支持域名、域名后缀、关键词、IP 段、规则集和规则集链接等匹配方式，并可从内置图标库、游戏厂商图标及 `igoutu` / `iconify` 在线检索配置图标（自动本地 SVG 缓存、深浅主题自适应并同步客户端）。目标分流从上往下匹配，先命中的算数。**IP 只管 IP，域名只管域名**，前置自定义分流和目标分流都一样：有域名的访问只看域名条件，一个都没命中就走兜底「其他」，按「其他」的出口走，不会再拿解析出来的 IP 去对任何 IP 段、geoip；IP 条件只管直接按 IP 发起、内核也认不出域名的连接。这样 DNS 和连接永远走同一边：兜底直连的域名问直连 DNS、连接也直连；想让某个站点走节点，把它的域名加进对应目标分流或前置自定义分流。内置的私网直连、订阅和节点站点直连不算分流，对所有连接生效。

![目标分流](docs/pic/router-settings-policies.webp)

**链式代理**：住宅 / 静态 IP 这类出口指定一个前置节点或节点组，编辑时支持链接与字段模式切换、自定义解析 DNS，可直接测速、看出口 IP 和归属；链式代理节点已纳入全站节点评分与后台持久化。

![链式代理](docs/pic/router-settings-chain-proxy.webp)

**DNS 设置**：集中配置 DNS 接管模式（dnsmasq 转发 / 防火墙劫持 / 关闭）、FakeIP 开关与自定义 IPv4 网段、直连与代理上游 DNS（支持 UDP / TCP / DoT / DoH 及多行回退解析）、指定域名 DNS、DNS 重写与域名过滤。

![DNS 设置](docs/pic/router-settings-dns.webp)

**后端设置**：集中管理 Open-Box 版本、自动更新与自动重启（内核 + 面板）、`sing-box` / `mihomo` 双内核预检切换、GeoSite / GeoIP 数据信息、内核服务控制、直连不进内核、屏蔽 QUIC、进内核前放行端口、Mihomo 额外 TLS 嗅探端口、IPv6、TUN 参数、带宽测试周期与评分权重、配置导入导出及诊断包导出。

![后端设置](docs/pic/router-settings-backend.webp)

**手机上打开面板**：同一个面板，窄屏自动改成单列 / 两列布局，悬浮胶囊底部导航（概览 / 代理 / 连接 / 设置，手机上的 App 见[客户端](#客户端)）。

<p>
  <img src="docs/pic/router-mobile-overview.webp" alt="手机端概览" width="45%">
  <img src="docs/pic/router-mobile-proxies.webp" alt="手机端代理" width="45%">
</p>

### 主要功能

- **双核引擎（`sing-box` / `mihomo`）**：完整安装包同时内置纯静态 `sing-box` 与 `mihomo` 双内核，后端设置支持切换前预检并一键切换，保留全部 Open-Box 分流策略、终端规则、DNS 过滤、端口放行、自动优选/负载均衡与共享网络配置，无需重新配置。
- **节点评分、业务优选与负载均衡**：支持按延时、抖动、可用率与下载带宽综合评分（权重可在后端拖拽调整，评分历史落盘 SQLite 持久化）；「业务优选」结合真实 TCP 连接表现对目标执行可靠性逃生与性能优选，并在概览保留最近 10 次改选明细；「负载均衡」按健康状态、并发占用与节点评分动态分流并发连接。
- **节点 6 页签悬浮窗与解锁检测**：全站节点统一提供「延时、带宽、评分、解锁、节点、风险」6 页签浮层，支持一键检测 6 项流媒体 + 6 项 AI 的地区与解锁状态、查看最近 10 次评分时间线及 Ping0 / Net.Coffee IP 风险评估。
- **全局图标库（内置 + `igoutu` / `iconify`）**：目标分流与节点组支持内置图标、90+ 游戏厂商/平台图标及 `igoutu`、`iconify` 在线检索，选中后自动下载本地 SVG 缓存、单色图标自适应深浅主题、已被引用的自定义图标自动保护防误删并同步至客户端。
- **DNS 重写目标可见**：连接、路由诊断和访问目标列表显示“原目标 → 重写目标”；`*.googleapis.cn → *.googleapis.com` 保留完整子域名前缀，根域需另建规则。
- **客户端配置独立保存**：选择哪份配置，就使用那份配置所属路由器同步的测试站点、测速地址、超时和延时颜色阈值；节点组沿用各自的检测间隔、容差和成功状态码。语言、主题、指定 Wi-Fi 暂停 VPN、按 App 分流等本机偏好也分别保存，切换配置不会借用另一份配置的设置。升级自动迁移原有偏好。
- **客户端直连 DNS**：在「设置 → 客户端」选择直连 DNS 使用当前网络（默认），或随配置使用路由器设置的直连 DNS；同步后生效。已同步配置和内容过滤快照可继续离线使用。
- **客户端配置同步**：连接中、已连接或指定 Wi-Fi 暂停时也可手动同步。手动同步会按需重载配置。自动同步默认关闭，开启后按路由器分别同步。运行中无法热切换的变更会先保存，待手动同步、暂停或下次连接时应用。
- **内容过滤规则管理**：在「设置 → 客户端 → 内容过滤」管理规则、脚本快照和启停状态，内置「YouTube」「今日头条」「知乎」三份默认快照。规则随配置同步到支持内容过滤的 iOS 客户端，由手机执行；离线可用，更新失败保留旧快照。升级保留已有规则及用户的编辑、停用和删除状态，备份恢复也包含规则与脚本。手机端仍需自行开启内容过滤并完成证书信任。
- **订阅与节点**：支持 Clash 配置、base64 节点分享和 `shadowsocks`、`vmess`、`vless`（含 REALITY）、`trojan`、`hysteria2`（含端口跳跃）、`tuic`、`anytls`、`wireguard`、`snell`、`mieru` 等协议。也可在「登录」页填写支持 Xboard / V2Board、兼容 Bearer JWT 令牌接口的站点 URL、UA、用户名和密码，自动识别接口协议并按需自动托管 `nut-bridge` 协议桥接，获取节点、倍率、套餐和流量信息；重置日期和有效期以站点实际返回为准。开启登录模式定期更新时密码在本地加密保存用于自动刷新，更新时保持指定 UA；支持按订阅单独开关「官网直连」「订阅链接直连」「节点直连」（双内核实时生效）、按单条链接暂停以及单节点分享。节点命名遵循 Open-Box 的重命名规则：有重命名时使用重命名，没有重命名时保留原名称。
- **节点组**：提供自动优选（url-test）、手动选择（select）、故障转移（failover）和负载均衡（loadbalance）四类节点组；动态组支持限定所属订阅、按关键词标签（逗号分隔，可选 OR 命中任一或 AND 全部命中）及排除词自动跟随订阅更新，留空代表全部节点（链式代理不进动态组，要用就加进静态组），静态组可以手工选择节点。故障转移组按主备页签排优先级且各页签支持动态成员：主用不通才切到备用，主用恢复再切回。自动优选、失败复查与故障转移的检测结果按节点、测速网址及成功状态码分别记录；失败后保留 10 秒复查，避免不同检测目标互相影响。恢复切回须经新的成功检测确认，旧测速缓存不会触发切回。
- **链式代理**：给住宅 / 静态 IP 这类出口（socks5 / http / https，可粘链接或分字段填写，支持自定义解析 DNS）指定一个前置节点或节点组，流量先经前置再到出口；建好后作为普通节点用在节点组、目标分流和终端分流里，并纳入全站节点评分与历史持久化。
- **目标分流**：规则可以直接填写，也可以添加规则集链接。规则集链接和本地规则明细可以同时保留、同时生效，不会因为导入明细而删除原有链接。规则集链接每 24 小时随内核启动更新一次，链接旁的「立即更新」可以马上重拉，内核自动加载新内容。
- **切换不重启内核**：目标分流在直连和代理之间切换、或热更新路由 / DNS 规则时只改写很小一份配置，内核不重启——已建立的连接不断（下载、视频、SSH 不受影响），新连接和 DNS 在 1 秒内按新线路走。只有设备没有 nftables 重定向（纯 tun）、切换又牵动入口旁路，或者分流结构改动必须重启时，才会自动重新部署并重启一次（右上角会明确提示待重启的具体变更项）。
- **TUN 参数**：后端设置里可改 tun 的协议栈（mixed / gvisor / system）、MTU 和内核自己发出的 TCP 连接的 MSS 钳制。MT6000 这类开着硬件流量卸载的机器有线口直连大文件损坏时，协议栈选 gvisor。
- **屏蔽 QUIC**：后端设置里的开关（默认开）。走代理线路的 QUIC（UDP 443）被拒绝，浏览器自动退回 TCP；直连的站点不受影响。不少节点转发 UDP 很差，YouTube 等走 QUIC 反而卡，所以默认开着；节点 UDP 很好的可以关掉。
- **规则集导入**：在目标分流编辑窗口点击“导入规则”，输入规则列表地址后可以先预览解析结果，再把域名、域名后缀、关键词、IP/CIDR 等明细导入目标分流。导入后的明细保存在本地，启动时不再依赖该远程规则链接。
- **订阅分享**：可以选择要分享的节点，设置标题和域名/IP，协议前缀支持 HTTP 或 HTTPS；保存一次即可生成并关闭窗口。分享列表支持展开/收起，单条分享可以启用或停用，也可以复制链接、刷新和删除。
- **DNS 接管**：支持接管 dnsmasq 转发、防火墙劫持和禁用三种模式（Debian / Ubuntu 另提供可选的 DNS 53 端口监听开关），支持自定义 FakeIP IPv4 网段（`/15`～`/24`），国内域名与代理域名分别解析。DNS 页先选路由器在「中国大陆」还是「中国大陆之外」（香港、澳门、台湾都属于「中国大陆之外」；新装、升级和点「恢复默认」时按出口公网 IP 自动判断，也可以手动切换），两侧上游可配置多行回退解析并支持 UDP / TCP / DoT（`tls://`）/ DoH，也可以选「上游 DNS」（路由器接口上 DHCP 分配或手动指定的 DNS）：「直连 DNS」给直连域名用，默认是上游 DNS；「代理 DNS」给走代理的域名用，在中国大陆默认 TCP 1.1.1.1、不能用上游 DNS（中国大陆的 DNS 对境外域名有污染），在中国大陆之外默认上游 DNS。代理 DNS 走哪条线路由目标分流按它的地址决定，和局域网设备访问这个地址一样（比如 1.1.1.1 落在「国外」里，就走「国外」此刻选的线路）；上游 DNS 固定直连。另提供「指定域名 DNS」（为特定域名或域名后缀指定直连上游，不再进入 FakeIP 或全局代理 DNS）和「DNS 重写」（把指定域名固定解析为某个 IP 或另一个域名）。开着域名过滤时，「域名解析查询」逐条列出查询和发起的终端设备（IP 加名称）；dnsmasq 模式下终端从 dnsmasq 的查询日志里认（日志写在内存里、面板边读边清，不进 logread），dnsmasq 用缓存直接答掉的查询也会记下来。
- **入口旁路**：后端设置里的「直连不进内核」开关（默认开）管着整套；关掉后所有流量进内核，连接页和流量统计才能看到直连流量，代价是直连也要过一遍内核转发。开着时两种模式自动选，不用配置。**默认放行**（FakeIP 开着、兜底走直连时）：走代理的域名拿到的是占位地址、一定进内核，其余目标只要解析到的地址不在「进内核」名单（走代理 / 拒绝的目标分流的 IP 集合）里，就在系统入口（nftables）直接放行——兜底直连、按域名直连的目标都不再经过内核。**默认进内核**（其余情况）：只有此刻走直连的目标分流里的 IP 集合（默认「国内」的 geoip-cn 等）在入口放行，和走代理的集合有重叠的段会扣掉再放。两种模式之间、直连 / 代理翻面，都只改写几份规则集文件，内核不重启。此刻是哪种模式、为什么，路由页「业务入口」那一步写着。**直连应答放行**（默认放行模式下）：入口只看得到 IP，挂在 Cloudflare 这类 CDN 上的直连站（比如测速站、走兜底直连的网站）的地址落在走代理的集合里，入口分不出域名。内核在把直连目标分流和兜底直连的 DNS 应答交给终端之前，先把其中会被送进内核的地址写进一个带超时的入口放行集合，终端拿到地址时连接已经在入口直接放走，第一条连接也不进内核。放行的地址按 DNS 应答的缓存时间保留（至少 15 分钟、最多一天）；重启内核时存下来，起来后按剩余时间写回去。终端分流里被指定走代理 / 拒绝的终端不参与这套放行：入口先按它们的来源跳过所有放行规则，它们的全部流量仍进内核。把目标分流从直连切到代理 / 拒绝、或者改过分流设置时整个清空重来（连同 dnsmasq 的缓存），从代理切回直连时只删掉不再需要放行的地址。在「连接」页关掉一条连接、或者重启内核，会顺带清掉系统里这条连接的跟踪记录，卡在内核里的 UDP 长连接会按当前规则重新判定。**直连终端**：终端分流里给某台终端选了「直连」时，它的新连接的第一个包由内核按规则预判，不命中前置自定义分流里走代理 / 拒绝的 IP 段、规则集、端口，就在入口放行、整条连接不进内核（本来就不进内核的连接不预判，多宽带选线不受影响）；它的 DNS 查询也交给内核按这台终端答，拿到的是直连解析的真实地址，dnsmasq 模式下同样如此。选了「不进内核」的终端也按终端答 DNS，万一拿到 FakeIP 占位地址，连接照常进内核，不会连不上。「订阅和节点站点直连」里的节点服务器地址同样按首包预判在入口放行，局域网设备直连节点服务器不经过内核。默认放行模式的边界：把一个目标分流从直连切到代理后，终端本地 DNS 缓存里还没过期的真实 IP 仍会按直连走；终端自带 DoH、开 FakeIP 之前缓存的真实 IP 同样不在保证内。
- **共享网络**：可以把内核入站开放给局域网中的其它设备作为代理使用，并支持为共享服务器指定出站节点或节点组。
- **终端分流与 IPv6**：给单个 IPv4 终端指定出站时，路由器能确认设备的 MAC 地址，就会让该设备的 IPv6 地址使用同一终端规则。IPv6 统一遵守后端全局设置；无法确认设备身份时不推断，网段规则仍只匹配各自的地址族。按 MAC 分流时，防火墙劫持模式的 DNS 也保留终端身份，支持 auto_redirect 和纯 TUN。
- **导出与导入**：把目标分流、节点组、DNS、面板设置打成一个文件，可选带上订阅和节点（含登录模式加密凭证）、链式代理、终端分流、共享网络；新设备导入后重启内核即可。文件不含面板密码。
- **流量统计**：按终端设备、节点和访问目标查看每日流量与小时钻取。
- **内容过滤规则恢复**：在「客户端 → 内容过滤」点击“恢复默认”，可离线恢复三份内置规则；保留用户自己添加的规则，恢复后在手机端同步。
- **内置规则数据库**：完整安装包自带 GeoSite / GeoIP 数据，首次安装和启动无需单独下载规则数据库。v0.1.527 已核对并同步 2026-12-30 UTC 的数据（2,064 份 GeoSite、261 份 GeoIP，提交 `3140c6bc`），支持按简体中文、繁体中文和英文说明（含 `@ads`、`@cn`、`@!cn` 等属性子集）搜索。
- **组件升级**：Open-Box 程序、`sing-box` / `mihomo` 双内核和 GeoSite / GeoIP 数据统一从本仓库 Release 获取；检查与下载自动优先直连 GitHub 并在不通时回退内置镜像，无需手动切换通道。升级前校验本地版本和文件完整性，版本一致且文件正常时直接复用不重复下载；完整安装包始终包含全部组件，新安装无需另行下载规则数据库。
- **LuCI 兜底页**：面板打不开时，可以从路由器的“服务 → Open-Box”页面启停服务、恢复直连或卸载。

### 下载

请从 [GitHub Releases](https://github.com/liandu2024/Open-Box/releases/latest) 下载对应架构的完整安装包：

- `x64`：x86_64 路由器 / 主机（通用压缩包 `.tar.gz`，以及 OpenWrt 网页直传安装包 `.ipk` / `.apk`）
- `arm64`：aarch64 路由器 / 主机（通用压缩包 `.tar.gz`，以及 OpenWrt 网页直传安装包 `.ipk` / `.apk`）

客户端的安装包见[客户端](#客户端)。

同一份安装包既能装在 OpenWrt 上，也能装在 Debian / Ubuntu（systemd）上，安装脚本会自行识别（见[安装](#安装)末尾）。

完整安装包包含纯静态 Go 面板、`sing-box` 与 `mihomo` 双内核和全部 GeoSite / GeoIP 数据（最低要求 256 MB 内存、256 MB 可用存储空间）。每个资产旁边都有 SHA256 校验文件。

作为旁路由使用（把终端的网关 / DNS 指向 Open-Box 所在设备）时，旁路由的 LAN 区域要打开「IP 动态伪装」（MASQUERADE），否则直连站点的回包不经旁路由、连接对不上，表现为只能上国外、打不开大陆网站。

### 安装

SSH 以 root 登录 OpenWrt 路由器后执行（脚本内部会自动优先直连 GitHub，访问不畅时自动回退内置镜像）：

```sh
curl -fsSL https://raw.githubusercontent.com/liandu2024/Open-Box/main/scripts/install.sh | sh
```

GitHub 无法直连时，先在可信设备从 [GitHub Releases](https://github.com/liandu2024/Open-Box/releases/latest) 下载同一版本的 `install.sh` 和对应架构完整包的 `.sha256`。将脚本复制到路由器，单独核对校验文件第一列的 64 位摘要。不要直接执行陌生镜像返回的脚本，也不要用下载包的同一个镜像提供的摘要充当独立校验。

1. 将下方 `TAG` 和 `EXPECTED` 替换为已核实的版本号和完整包 SHA256。
2. 在路由器上运行已确认来源的脚本。`--mirror` 可指定镜像前缀，也可省略前缀让脚本轮询内置镜像。

```sh
TAG='vX.Y.Z'
EXPECTED='从可信来源独立取得的64位十六进制摘要'
OPENBOX_INSTALL_VERSION="$TAG" sh install.sh --mirror https://ghfast.top --expected-sha256 "$EXPECTED"
```

也可在已核实 `install.sh` 来源的前提下，使用内置镜像自动下载并校验。

```sh
sh install.sh --mirror
```

对启用签名的发行版，支持 Ed25519 的 OpenSSL 3 会先校验官方签名，`--expected-sha256` 会额外核对完整包。没有可用的验签工具时，脚本只接受 GitHub 直连摘要、两个不同镜像一致的摘要或指定的独立摘要。开发版若尚未配置官方公钥，会明确提示兼容校验。仅支持 `wget` 的设备可用 `wget -qO-` 代替 `curl -fsSL`。

安装过程中会问一次面板端口（默认 **3036**，直接回车即可）。端口会先检查是否可用——被别的程序占用、或与 Open-Box 自己和系统的端口冲突时，会说明原因并让你重填。也可以用 `--port` 直接指定，例如将末尾的 `| sh` 改为 `| sh -s -- --port 3080`。装完之后还能改，见[修改面板端口](#修改面板端口)。

安装要求：OpenWrt（推荐 OpenWrt 24 / iStoreOS 24 及以上；面板与双内核均为纯静态二进制，无外部 libc / Node 运行时依赖）、x86_64 或 aarch64、至少 256MB 可用存储空间和 256MB 内存（安装包内置 `sing-box` 与 `mihomo` 双内核，低内存设备默认推荐使用 `sing-box`，也可在面板后端设置预检后一键切换至 `mihomo`）。安装 / 升级脚本会检查并尝试用 opkg 或 apk 补齐系统依赖（kmod-tun、kmod-nft-queue、kmod-nft-nat、kmod-veth、ip-full、ca-bundle）；软件源不通时只提示、不中断，可稍后按提示手动安装，设 `OPENBOX_SKIP_DEPS=1` 可跳过这一步。

安装完成后，用浏览器打开 `http://<路由器 LAN 地址>:<面板端口>`（安装脚本结束时会打印这个地址），**首次打开时设置面板密码**。以后忘了密码不用重装，见下面的[忘记面板密码](#忘记面板密码)。

#### 离线安装（OpenWrt 网页直传软件包 / 本地包安装）

- **OpenWrt / iStoreOS 网页直传安装（无需 SSH，适合远程协助，建议 ≥ 512 MB 内存）**：
  1. 从 [GitHub Releases](https://github.com/liandu2024/Open-Box/releases/latest) 按路由器系统与架构下载对应软件包：
     - **OpenWrt 24 / iStoreOS 24 及之前（`opkg`）**：下载 `open-box-<版本>-openwrt-arm64.ipk` 或 `open-box-<版本>-openwrt-x64.ipk`；
     - **OpenWrt 25 及以上（`apk`）**：下载 `open-box-<版本>-openwrt-arm64.apk` 或 `open-box-<版本>-openwrt-x64.apk`（注意不要和安卓客户端 `open-box-android-*.apk` 混淆；若较早版本的 OpenWrt 25 网页上传提示 `UNTRUSTED signature`，可改用 SSH 执行 `apk add --allow-untrusted <上传后的文件路径>`）；
  2. 打开路由器后台「**系统 → 软件包 → 上传软件包...**」（iStoreOS 也可在 iStore 手动安装中上传），选择该软件包并确认安装；
  3. 全程不联网，自动校验 CPU 架构、清理旧版脚本安装残留（保留 `/opt/open-box/data`）、铺装服务与 LuCI 页面并启动面板（新装默认端口 **3036**，覆盖升级保留原端口与数据）；装完刷新浏览器即可在「服务 → Open-Box」看到入口，打开 `http://<路由器 LAN 地址>:3036` 设置初始密码。
- **SSH 离线安装（256 MB 低内存 OpenWrt 或 Debian / Ubuntu）**：将对应架构的完整 `.tar.gz`（可选连同同名 `.sha256`）和 `install.sh` 传到机器后执行：

```sh
sh install.sh --file /opt/open-box-<版本>-linux-<架构>.tar.gz
```

脚本会跳过联网下载与软件源更新，自动校验架构与同目录 `.sha256`（若存在），且不会删除原安装包。使用启用签名的安装脚本时，请保留包的原文件名，并将同版本的 `open-box-release-manifest.json` 和 `open-box-release-manifest.json.sig` 放在包旁。设备缺少可用验签工具时，请追加 `--expected-sha256 "$EXPECTED"`，摘要按上面的步骤独立取得。

#### Debian / Ubuntu

同样的安装、升级、卸载命令也适用于 Debian / Ubuntu（需要 systemd；在 Ubuntu 24.04 上验证过），以 root 或 `sudo` 执行即可。脚本会识别系统：服务交给 systemd（`openbox.service` 内核、`openbox-panel.service` 面板），命令行 `open-box` 放在 `/usr/local/bin`；面板与内核均为纯静态二进制，直接原生运行，不再需要额外下载 Node 运行时。依赖用 apt 补齐（nftables、iproute2、ca-certificates），tun / nftables 内核模块随发行版内核自带。

和 OpenWrt 的差别：

- 没有 LuCI 页面，也没有 dnsmasq 分流模式——DNS 只有「防火墙劫持」和「关闭」两种；本机用 systemd-resolved 的话它的上游查询同样会被内核接管，不需要改 resolved 的配置。
- 防火墙由你自己管理：脚本不会写任何放行规则。装了 ufw / firewalld 之类的话，要自己放行面板端口，以及（作为旁路由时）局域网到本机的转发。
- 面板以 root 运行，默认使用 HTTP。面板密码仅保存哈希，忘记密码时可用 root 权限[重置密码](#忘记面板密码)。**不要把面板端口暴露到公网**。需要远程访问时请走 VPN、SSH 隧道或带 TLS 的反向代理，并限制来源地址。
- 内核启动时会打开 IP 转发（`net.ipv4.ip_forward=1`，原来关着的话停止时关回去），这样局域网终端把网关 / DNS 指向这台机器就能走它分流；只给本机用的话不用管。
- 排障看 `journalctl -u openbox -u openbox-panel`；紧急恢复直连 `systemctl stop openbox`。

### 修改面板端口

新装的默认端口是 **3036**；**v0.1.216 及更早装的机器升级后端口不变**（还是 2026），不会被新默认值挪走。

两种改法，效果一样：

- **LuCI 页面**：路由器管理界面 → 服务 → Open-Box，「Open-Box 面板」那张卡片的按钮排末尾点「修改端口」。填新端口保存即可；有冲突不会保存并告诉你原因，面板正在运行的话会自动重启一次。
- **SSH**：`open-box port` 看当前端口，`open-box port 3080` 改成 3080。

改完记得用新地址访问面板。

### 忘记面板密码

LuCI「服务 → Open-Box → 密码状态」、SSH 菜单第 1 项和 `open-box password` 都只显示密码是否已设置。忘记密码时，以 root 登录 SSH，执行以下命令并按提示输入两次新密码。输入时不回显，也不会将密码写入命令历史。

```sh
open-box password --reset
```

重置会注销原有面板会话，保留订阅、规则和其他配置。也可以用 `open-box password --clear` 清除密码，随后任何能访问面板的人都可以首次设置密码。请先限制面板访问范围，再立即完成设置。仍能登录时，可直接在面板「设置」页修改密码。

`open-box check` 检查新版本，`open-box update` 直接升级，`open-box restart` 重启内核和面板，`open-box uninstall` 卸载。

### 升级

可在面板“设置 → 后端设置”检查更新，或用 SSH 运行已安装的升级脚本。OpenWrt 与 Debian / Ubuntu 使用同一条命令，默认优先直连并按需回退到内置镜像。

```sh
sh /opt/open-box/update.sh
```

需要优先使用内置镜像时，运行以下命令。启用签名的版本会用已安装的面板先验签，再校验下载的内容。首次从旧版迁移时，请在可信设备从官方 Release 获取并核实 `update.sh`，复制到安装目录以外的路径后再执行，避免直接运行镜像返回的脚本。

```sh
sh /opt/open-box/update.sh --mirror
```

升级会保留订阅、规则和面板密码，并校验 Open-Box、`sing-box` / `mihomo` 双内核和 GeoSite / GeoIP 组件。相同且完整的组件直接复用，只有变化、缺失或损坏的组件才会从本仓库 Release 下载。

#### 回退到上一个版本

如果升级后面板或内核异常，可以用下面的命令回退：脚本会到 GitHub 查当前版本之前最近的正式 Release（直连不通自动回退内置镜像），重新下载那一版的完整安装包装回去。路由器本机不保留旧版备份，所以回退需要能访问 GitHub 或内置镜像；订阅、规则、面板密码等数据目录不会被动：

```sh
sh /opt/open-box/update.sh --rollback
```

如 GitHub 无法直连，可优先使用内置镜像。

```sh
sh /opt/open-box/update.sh --rollback --mirror
```

命令会自动识别路由器架构，下载上一个版本的完整安装包，校验后再替换当前文件。启用验签时，只有带有效签名的版本才能回退。校验或替换失败会保留现有安装。

### 卸载

以 root 身份运行本机已安装的卸载脚本。脚本会停止服务，默认保留 `/opt/open-box/data` 中的订阅和配置数据。终端询问是否保留时，按回车即可。

```sh
sh /opt/open-box/uninstall.sh
```

若要连同数据库、订阅和规则集一起删除，请先备份需要保留的数据，再运行以下命令。

```sh
sh /opt/open-box/uninstall.sh --purge
```

## 客户端

Open-Box App 把家里路由器端的分流规则带到手机、电脑上：在外面也按同一套规则分流，App 里的内核和路由器端是同一个 sing-box。Android、macOS、Windows、Linux 四个平台同一套界面和功能：

- **节点分流**：在面板「设置 → 客户端」的「节点分流（客户端）」里扫共享网络服务器的码（电脑上粘贴链接），再输入面板上显示的 4 位配对码。App 按所在地区选一组规则（「地区分流」，可以自动定位），国内网站本地直连，其余经家里的路由器出去；路由器要有公网 IP。
- **本地分流**：扫面板「本地分流（客户端）」的码（电脑上粘贴链接），或导入那里导出的文件，再输入面板上显示的 4 位配对码。路由器的订阅节点、节点组、目标分流、链式代理整套导进 App，App 自己分流、不经过路由器；路由器上改了配置，在 App 里同步一下就跟上，同步时也会带回路由器当前的手动策略选择；订阅在 App 本机按计划刷新。
- **低密度二维码**：路由器和客户端升级到 0.1.352 后，节点分流像本地分流一样使用紧凑配对码，节点名称和协议参数不会再让二维码变密。首次导入时客户端需能访问路由器面板；没有公网面板地址时，先连接路由器所在局域网。新客户端仍兼容旧二维码。
- **配对码**：每份配置（每台共享网络服务器、本地分流）各有一个配对码，码或导出文件泄露了，别人没有配对码也导入不了。在面板二维码弹窗里可以更换配对码，换了以后之前导入的设备全部失效（节点分流同时更换这台服务器的密码），路由器与客户端升级到 0.1.350 后，点击客户端的同步按钮即可输入新配对码，验证通过后同步原配置并保留本机设置，无需重新扫码。旧节点配置升级后需要验证一次当前配对码。客户端 0.1.345 起支持配对码导入。
- **和路由器一样的分流**：选了直连的流量不进内核；「连接」页能看每条连接走哪条线路、看内核日志，「路由」页签输入网址就能看它按哪条规则走（规则路由）、实际访问时怎么走（真实路由）。
- **其他**：连上指定的 Wi-Fi（比如到家后）自动暂停 VPN、IPv6 开关、简体 / 繁體 / English、亮色 / 深色主题。

安装包都在 [Releases](https://github.com/liandu2024/Open-Box/releases)：`open-box-android-<版本>.apk`、`open-box-macos-<版本>-arm64.dmg`、`open-box-windows-<版本>-x64-setup.exe`、`open-box-desktop-linux-<版本>-amd64.deb`，也可以在面板「设置 → 客户端」最上面的「客户端下载」里直接点。客户端只在有更新时随版本发布；最新版没带的话，它的版本说明末尾「客户端下载」一节有最新安装包的链接，也可以在 Releases 列表里往前找。

客户端「设置 → 配置」中，检测到配对失效或配对码已更换时，配置名称右侧会显示红色「！」。点击可查看原因并同步，输入正确的新配对码、同步成功后警告自动消失；本地分流和节点分流都支持。

0.1.361 修复了订阅导入时丢失 TUIC / Hysteria2 证书指纹、WireGuard 预共享密钥及 MTU 的问题。路由器与客户端请同步更新；升级后刷新对应订阅，补回旧节点记录中已丢失的参数。使用证书指纹的节点仍会校验证书身份，指纹不匹配时拒绝连接。

### Android 客户端

- **系统要求**：Android 12 及以上、64 位 ARM。
- **安装与升级**：从 [Releases](https://github.com/liandu2024/Open-Box/releases) 下载最新的 `open-box-android-<版本>.apk`（或在面板「设置 → 客户端」的「客户端下载」里点 Android 图标），第一次手动安装（系统会提示允许安装来自浏览器 / 文件管理器的应用）；以后在 App「设置 → 检查更新」里一键升级。

首页（节点分流）、代理 · 策略（本地分流）、连接 · 路由、设置：

<p>
  <img src="docs/pic/app-home.webp" alt="App 首页" width="45%">
  <img src="docs/pic/app-proxies.webp" alt="App 代理 · 策略" width="45%">
</p>
<p>
  <img src="docs/pic/app-route.webp" alt="App 连接 · 路由" width="45%">
  <img src="docs/pic/app-settings.webp" alt="App 设置" width="45%">
</p>

### macOS 客户端

App 常驻菜单栏，退出 App 就断开 VPN；设置里有开机自启开关（默认关）。

- **系统要求**：Apple 芯片（M1 及以后）的 Mac，macOS 14 及以上。
- **安装**：从 [Releases](https://github.com/liandu2024/Open-Box/releases) 下载最新的 `open-box-macos-<版本>-arm64.dmg`（或在面板「设置 → 客户端」的「客户端下载」里点 macOS 图标），打开后把 Open-Box 拖进「应用程序」。App 没有 Apple 开发者签名，第一次打开会提示无法验证：到「系统设置 → 隐私与安全性」最下面点「仍要打开」（macOS 15 起右键「打开」已经绕不过去）。第一次打开还会请你输一次电脑密码，装一个后台服务（建立 VPN、修改系统 DNS 用，断开后自动还原）。
- **升级**：在 App「设置 → 检查更新」里一键升级，不用再点「仍要打开」；后台服务有变化时会再请你输一次电脑密码。
- **卸载**：App「设置 → 卸载 Open-Box」。
- 「连接指定 Wi-Fi 暂停」要允许 App 使用位置信息（macOS 只把 Wi-Fi 名称给有定位权限的 App）。

首页（节点分流）、代理 · 策略（本地分流）、连接 · 路由、设置：

<p>
  <img src="docs/pic/mac-home.webp" alt="macOS 首页" width="45%">
  <img src="docs/pic/mac-proxies.webp" alt="macOS 代理 · 策略" width="45%">
</p>
<p>
  <img src="docs/pic/mac-route.webp" alt="macOS 连接 · 路由" width="45%">
  <img src="docs/pic/mac-settings.webp" alt="macOS 设置" width="45%">
</p>

### Windows 客户端

App 常驻任务栏右下角：关掉窗口还在后台，左键点图标打开窗口，右键菜单里可以连接 / 断开、退出；退出 App 就断开 VPN。设置里有开机自启开关（默认关）。

- **系统要求**：Windows 10 / 11，64 位。
- **安装**：从 [Releases](https://github.com/liandu2024/Open-Box/releases) 下载最新的 `open-box-windows-<版本>-x64-setup.exe`（或在面板「设置 → 客户端」的「客户端下载」里点 Windows 图标），双击安装。安装包没有代码签名，运行时会提示「Windows 已保护你的电脑」：点「更多信息 → 仍要运行」，再在用户账户控制里点「是」。安装时会装一个后台服务（建立 VPN 用）。
- **升级**：在 App「设置 → 检查更新」里一键升级：用户账户控制里点一次「是」，装好后 App 自动重新打开。
- **卸载**：App「设置 → 卸载 Open-Box」，或在 Windows「设置 → 应用 → 已安装的应用」里卸载 Open-Box。
- 「连接指定 Wi-Fi 暂停」在 Windows 11 24H2 及以后要在「设置 → 隐私和安全性 → 位置」里打开定位服务、允许桌面应用访问位置（Windows 只把 Wi-Fi 名称给有定位权限的应用）。

首页（节点分流）、代理 · 策略（本地分流）、连接 · 路由、设置：

<p>
  <img src="docs/pic/win-home.webp" alt="Windows 首页" width="45%">
  <img src="docs/pic/win-proxies.webp" alt="Windows 代理 · 策略" width="45%">
</p>
<p>
  <img src="docs/pic/win-route.webp" alt="Windows 连接 · 路由" width="45%">
  <img src="docs/pic/win-settings.webp" alt="Windows 设置" width="45%">
</p>

### Linux 客户端

关掉窗口 App 还在后台，顶栏托盘图标的菜单里可以打开窗口、连接 / 断开、退出；退出 App 就断开 VPN。设置里有开机自启开关（默认关）。

- **系统要求**：Ubuntu 22.04 / 24.04、Debian 12，64 位 x86（amd64），GNOME 或 KDE 桌面。GNOME 要有 AppIndicator 扩展才显示托盘图标（Ubuntu 自带；Debian 要装 `gnome-shell-extension-appindicator`），没有托盘时从应用列表再打开 Open-Box 就回到窗口。
- **安装**：从 [Releases](https://github.com/liandu2024/Open-Box/releases) 下载最新的 `open-box-desktop-linux-<版本>-amd64.deb`（或在面板「设置 → 客户端」的「客户端下载」里点 Linux 图标），在下载目录里运行 `sudo apt install ./open-box-desktop-linux-<版本>-amd64.deb`，装好后在应用列表里打开 Open-Box。安装时会装一个后台服务（建立 VPN、接管系统 DNS 用，断开后自动还原）。
- **升级**：在 App「设置 → 检查更新」里一键升级，不用输密码，装好后 App 自动重新打开。
- **卸载**：App「设置 → 卸载 Open-Box」，或运行 `sudo apt purge open-box-desktop`。
- 同一台电脑上装着路由器端 Open-Box（Debian / Ubuntu 版）、而且它的内核在跑时，App 不会连接，要先在它的面板里停止内核。

首页（节点分流）、代理 · 策略（本地分流）、连接 · 路由、设置：

<p>
  <img src="docs/pic/linux-home.webp" alt="Linux 首页" width="45%">
  <img src="docs/pic/linux-proxies.webp" alt="Linux 代理 · 策略" width="45%">
</p>
<p>
  <img src="docs/pic/linux-route.webp" alt="Linux 连接 · 路由" width="45%">
  <img src="docs/pic/linux-settings.webp" alt="Linux 设置" width="45%">
</p>

## 许可证

本仓库公开安装、升级、卸载及 Docker 部署所需脚本、使用文档和官方发行版。Open-Box 自有程序适用根目录 [LICENSE](LICENSE)，未经许可禁止复制传播、再分发、反编译及制作换名衍生产品。上游 zashboard 的 MIT 代码、`sing-box` 与 `mihomo` 内核及其他第三方组件继续遵守各自开源许可证；许可范围及历史许可说明见 [COPYRIGHT.md](COPYRIGHT.md)。

## Star 增长

<a href="https://www.star-history.com/#liandu2024/open-box&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=liandu2024/open-box&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=liandu2024/open-box&type=Date" />
    <img alt="Open-Box Star 增长图" src="https://api.star-history.com/svg?repos=liandu2024/open-box&type=Date" />
  </picture>
</a>
