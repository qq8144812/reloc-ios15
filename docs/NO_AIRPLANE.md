# 免飞行模式远距离定位（1.0.7-ios15 · snapback guard）

> 目标：**不再需要开飞行模式、不再需要关定位服务、不再需要 Surge / Shadowrocket。**
> 选点 → 点「开始定位」→ 定位就过去了，跨省跨洲一样。

---

## 一、为什么原来必须开飞行模式

Reloc 的注入路径是**虚拟 MFi 配件**：本机起一个 iAP2 端点，冒充外接 GPS，把 NMEA-0183
（$GPGGA / $GPRMC）喂给 locationd。这条链路本身没有问题，问题出在 locationd 里一个叫
**CLNmeaScreener** 的筛选器。

它做的是「合理性校验」：

1. 拿到配件报上来的坐标；
2. 用本机当前扫到的 **Wi-Fi BSSID / 基站** 去问 Apple 的定位校验服务
   （gs-loc.apple.com、国内 gs-loc-cn.apple.com）「这些热点在哪」；
3. 两边一比对，**偏差超过约 15 km** 就判定这条 NMEA 不可信 → 丢弃、冻结推算、回弹到真实位置。

所以原来的三套办法本质上是同一件事——**让第 2 步拿不到答案**：

| 办法 | 实际作用 | 代价 |
| :-- | :-- | :-- |
| 飞行模式 + 彻底关 Wi-Fi | 没有 Wi-Fi/基站可扫，校验无从做起 | 断网，地图不刷新，微信收不到 |
| 关定位服务再打开 | 把 locationd 的缓存和状态清掉，配件成为「唯一信源」 | 要手动操作，进设置来回切 |
| Surge / Shadowrocket 规则 REJECT gs-loc | 在代理层把这两个域名拒掉 | 得另外买 App、配规则 |

App 里原来那个「>15 km 警告」和「一键刷新定位服务」的 PiP 引导，就是给这三套办法做提示的。

---

## 二、这次的改法：把校验通道直接掐死，且在 App 内部完成

新增一个**应用内 packet tunnel 网络扩展**（RelocTunnel.appex），只干一件事：

    gs-loc.apple.com     → NXDOMAIN
    gs-loc-cn.apple.com  → NXDOMAIN

locationd 问不到「这些 Wi-Fi 在哪」，CLNmeaScreener 就没有依据否定配件坐标，
于是**任何距离的配件定位都会被采纳**。这就是 Surge 规则做的事，只不过现在不需要第三方 App、
不需要手动配置，跟着会话自动起停。

### 关键设计：它不会碰别的流量

    NEPacketTunnelNetworkSettings
    ├── ipv4Settings
    │   ├── addresses      = 10.7.7.2/32          ← 隧道自己的地址
    │   └── includedRoutes = 10.7.7.1/32          ← 只接管这一个 /32
    └── dnsSettings
        ├── servers        = [10.7.7.1]           ← 假 DNS, 永远不出设备
        └── matchDomains   = [gs-loc.apple.com, gs-loc-cn.apple.com]

- includedRoutes 只有一条 /32，**默认路由不进隧道**：地图瓦片、搜索、路况、微信全部走原网络。
- matchDomains 把 DNS 也限定在这两个域：只有这两个名字的查询会被送到 10.7.7.1。
- 万一某个系统版本不认 matchDomains、把别的查询也丢进来，扩展里有兜底转发
  （223.5.5.5 → 119.29.29.29 → 1.1.1.1，900 ms 超时），不会把整机 DNS 弄死。
- 被拦的域名回 NXDOMAIN 而不是静默丢包：locationd 立刻拿到否定结果，不用等超时。

### 时序

    点「开始定位」
      └─ startSessionInternal()
           ├─ SnapbackGuard.activate()      ← 先把 DNS 通道掐死
           │    └─ NETunnelProviderManager.saveToPreferences → startVPNTunnel
           └─ AccessoryLocationSession.start()   ← iAP2 握手 / MFi / 首条 NMEA

隧道起得比 iAP2 握手快得多（iAP2 + 认证通常几百毫秒到数秒），所以第一条 NMEA 到达时
校验通道已经是死的。停会话时隧道一起关掉，真实 GPS 立刻能回来——恢复流程不用改。

---

## 三、代码落点

| 文件 | 作用 |
| :-- | :-- |
| RelocTunnel/PacketTunnelProvider.swift | NEPacketTunnelProvider 子类：装分流设置、收包、对命中域名回 NXDOMAIN、兜底转发、自己拼 IPv4/UDP 头与校验和 |
| RelocTunnel/DNSMessage.swift | 最小 DNS 线格式：取 QNAME、复制 question 段、按 RCODE 生成应答、域名后缀匹配 |
| Reloc/Core/Swift/SnapbackGuard.swift | App 侧控制器：建/存/起/停 NETunnelProviderManager，状态机、错误映射、两个偏好开关 |
| Reloc/Core/Swift/RelocViewModel.swift | 会话起停挂钩 + objectWillChange 转发（让 >15 km 横幅跟着隧道状态变） |
| Reloc/UI/MapPickerView.swift | >15 km 横幅改成三态：已拦截（绿）/ 正在起（蓝）/ 未启用（琥珀，保留旧文案） |
| Reloc/UI/AntiSnapbackRulesSheet.swift | 顶部新增内置拦截开关 + 实时状态 + 扩展拦截开关；原来的代理规则原样保留在下面 |
| Reloc/Support/Reloc-TrollStore-Appex.entitlements | 扩展进程的 packet-tunnel-provider 授权（nehelper 只认扩展二进制自己的授权） |
| project.yml | 新 target RelocTunnel（com.apple.networkextension.packet-tunnel），主包 embed: true |

协议日志里会多一条 snapback_guard_requested，带 enabled / extended / hosts，
装完想确认有没有生效，看这一条最快。

---

## 四、安装与授权：只有 TrollStore 包才带得动

com.apple.developer.networking.networkextension 是**受限授权**：

| 安装方式 | 隧道能否启动 |
| :-- | :-- |
| **TrollStore / 越狱**（Reloc-TrollStore.ipa） | 能。ldid 直接写授权，主包和 appex 都签了 |
| 证书签名（AltStore / SideStore / Sideloadly / ESign） | 不能。个人团队描述文件里没有这个授权，硬塞会让 installd 整个包都装不上 |

所以：

- 证书包里的 appex **故意不带** networkextension 授权 → 装得上、开得起来，只是
  SnapbackGuard 会停在「当前安装不支持网络扩展」，行为退回原来的 >15 km 限制。
- 想要免飞行模式，就用**巨魔包**。

第一次点「开始定位」时，iOS 会弹一次系统框：

    「Reloc」想要添加 VPN 配置 → 允许 / 不允许

点**允许**，之后不再问。状态栏会多一个 VPN 图标，这是正常的——那就是拦截通道本身。
设置页「防回弹规则」里能随时关掉它（关掉后立刻恢复原行为）。

---

## 五、装完怎么验

1. **看状态**：地图页选一个 500 km 外的点，>15 km 横幅应该显示
   「无需飞行模式 · gs-loc 已拦截」，颜色是绿的，而不是琥珀色的「请开飞行模式」。
2. **看 VPN 图标**：点开始定位后状态栏出现 VPN 图标，停会话后消失。
3. **看日志**：协议日志里 snapback_guard_requested 之后不应再出现 CLNmeaScreener
   相关的冻结/回弹事件；isProducedByAccessory 应为真。
4. **反证**：把设置里的内置拦截关掉，同样的远距离点会立刻退回「要开飞行模式」的老行为——
   说明生效的确实是这条通道。

### 还是回弹怎么办

按顺序试，都是设置页「防回弹规则」里的开关：

1. 打开 **扩展拦截（gsp WPS 域）** —— 少数系统版本走的是 gsp-ssl.ls.apple.com 一族，
   不在默认两个域名里。开了之后 Apple 地图的 Wi-Fi 定位也会被挡（蓝点精度下降，但这正是目的）。
2. 跑一次 **一键刷新定位服务**（PiP 倒计时）—— 清掉 locationd 里**已经缓存**的旧 Wi-Fi 定位。
   隧道只能拦新查询，拦不住内存里已有的缓存；缓存老化后自然失效，刷新只是让它立刻失效。
3. 确认没装别的 VPN/代理抢 DNS。

---

## 六、构建

CI（.github/workflows/build-ios15.yml）和本地 scripts/build-ios15.sh 都已经改好：

- 编完先校验 Reloc.app/PlugIns/RelocTunnel.appex 是否存在、NSExtension 是否对，缺了直接 fail；
- 巨魔包对主包和 appex **分别** ldid -S 各自的授权；
- 证书包**先签 appex 再签主包**（顺序反了主包会记下未签名扩展的摘要）；
- 产物里会 strings | grep packet-tunnel-provider 自检授权是否真的写进二进制。
