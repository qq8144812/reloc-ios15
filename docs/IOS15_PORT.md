# Reloc iOS 15 移植说明（1.0.7-ios15）

部署目标从 **iOS 16.0** 下调到 **iOS 15.0**，同时出 **巨魔版** 与 **证书版** 两种安装包。
本文件记录每一处改动、两个「装上就废」的根因，以及 iOS 15 上的行为差异。

---

## 一、两个症状的根因

### 1. 装上打开闪退

**根因：AppIntents.framework 在 iOS 15 上不存在，但被强链接了。**

RelocApp.swift 顶部有 import AppIntents，init() 里第一句就是
RelocAppShortcuts.updateAppShortcutParameters()。Swift 编译器会给 AppIntents 写一条
LC_LOAD_DYLIB，dyld 在 iOS 15 上找不到这个库 → 进程在 main() 之前就被杀掉。
表现就是「图标点开、白一下、直接回桌面」，日志里是：

    dyld: Symbol not found: _$s10AppIntents... / Library not loaded: AppIntents.framework

**修法（三件套，缺一不可）：**

1. project.yml 里加 -weak_framework AppIntents，依赖声明改 weak: true；
2. RelocAppIntents.swift 里 10 个类型全部加 @available(iOS 16.0, *)；
3. 所有调用点改走 RelocShortcuts.refresh()，内部 if #available(iOS 16.0, *) 守卫。

另外还有第二个只在 15 上炸的东西：SettingsIconBadge 用了 color.gradient，
Color.gradient 是 iOS 16.0+，已换成显式 LinearGradient。

### 2. 「开始定位」按钮是灰的、点不动

**根因：按钮的可用性被 MFi 证书绑死了。**

    // 改之前
    public var canStartSession: Bool {
        mfiSigner != nil && !snapshot.isRunning     // ← 没有证书 = 永远 false
    }

而 mfiSigner 只在 Resources/MFi/certificate.p7b + identity.pk8 都存在时才非 nil。
源码仓库里 Resources/MFi/ 只有一个 .gitkeep（证书在 .gitignore 里），
所以**自己编译出来的包必然是灰按钮**，而且点了连报错都没有（disabled 直接吞掉点击）。

**修法（三层兜底，按钮不再可能变灰）：**

1. canStartSession / canStartRouteSession 去掉 mfiSigner != nil 条件，只判断运行状态；
2. 新增 resolvedMFiSigner：优先用内置证书 → 其次 Documents/MFi/（可热替换，不用重编译）
   → 最后用 RLIdentityFactory 在运行时**现场生成**一对 P-256 密钥 + 自签 X.509 证书；
3. AccessoryLocationSession 的 mfiSigner 参数改成可选，配合
   SessionConfiguration.relaxedAuthentication：没有身份时不再中断会话，
   而是照常建立 iAP2 链路、照常发 NMEA，并在协议日志里明确写出
   mfi_certificate_unavailable / mfi_challenge_unanswerable。

> 自签证书过不了 Apple 根链的 MFi 校验（这是密码学，不是代码能绕的）。
> 但巨魔 / 越狱环境的 accessory 校验路径通常放宽，自签身份可以直接被接受；
> 正版证书用户把 certificate.p7b + identity.pk8 放进
> Documents/MFi/ 就自动用真的，不用重新打包。

---

## 二、iOS 15 的 API 降级清单

| 原实现 | iOS 版本 | iOS 15 分支 |
| :-- | :-- | :-- |
| NavigationStack（8 处） | 16.0 | RelocNavigationContainer → NavigationView + navigationViewStyle(.stack) |
| presentationDetents([.fraction, .large]) | 16.0 | relocSheetDetents(fraction:) → 15 上退化为普通全高 sheet |
| presentationDragIndicator | 16.0 | 同上，一并收进 shim |
| ViewThatFits（搜索下拉 2 处） | 16.0 | RelocFitOrScroll → 15 上直接 ScrollView |
| toolbarBackground(.hidden, for: .tabBar) | 16.0 | relocHideTabBarBackground() → 15 上保持默认 tabBar 材质 |
| Color.gradient | 16.0 | 显式 LinearGradient(colors: [c, c.opacity(0.82)]) |
| AppIntents（4 个快捷指令 + AppShortcutsProvider） | 16.0 | 整个模块 @available(iOS 16.0, *)，15 上静默关闭 |
| RelocAppShortcuts.updateAppShortcutParameters()（8 处） | 16.0 | RelocShortcuts.refresh() |
| onChange(of:) { old, new in } | 17.0 | 原本就有 relocOnChange 兼容层，保留 |
| CLBackgroundActivitySession | 17.0 | 原本就有 #available 守卫，保留 |
| AVPictureInPictureController.ContentSource | 15.0 | 无需改动（15 已有） |
| CLLocation.isProducedByAccessory | 15.0 | 无需改动（15 已有） |

新增文件 **Reloc/Core/Swift/RelocCompat.swift** 承载全部兼容层，其余文件只做最小替换。

---

## 三、CoreAccessories 私有接口的 ABI 探测

iOS 15 的 CoreAccessories 和 16+ 的差别不止版本号：

- createEndpointWithTransportType:andProtocol:... 的参数个数在不同版本上不同
  （有没有末尾的 publishConnection:、有没有 forConnectionWithUUID:）；
- ACCTransportType / ACCEndpointProtocol 的**枚举数值**不是跨版本稳定的。

原代码把 transport=5, protocol=4 写死，并且任一 selector 签名对不上就整体报
incompatible_abi 直接失败——在 iOS 15 上基本等于不可用。

**新的探测流程（RLVirtualAccessoryTransport.m）：**

1. 依次尝试加载 CoreAccessories / AccessoryTransport / AccessoryNavigation 三个私有框架路径；
2. 用 NSMethodSignature 解析出本机支持的 endpoint 创建签名（6 参 / 5 参 / 4 参三种形态）；
3. 按候选表逐个尝试 (transport, protocol) 组合，每个组合都真正做一次
   0xFF 0x55 0x02 0x00 0xEE 0x10 探测帧往返；
4. 拿到回显的那一组写入 NSUserDefaults 缓存（key 带系统版本号），下次启动直接命中，不再扫描；
5. 全部失败时把 ACCTransportClient 的**完整 selector 列表**打进协议日志，
   方便直接把日志贴回来定位。

候选表：

    {5,4} {5,0} {0,4} {0,0} {1,4} {4,4} {5,3} {0,3} {3,4} {2,4} {4,0} {1,0}

前 4 组用 1.2s 超时，后面用 0.55s，最坏一次冷启动约 8 秒完成发现，之后秒开。

---

## 四、出包

    # 1) 未签名 + 巨魔包
    ./scripts/build-ios15.sh

    # 2) 再加证书签名包
    SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" ./scripts/build-ios15.sh

产物：

| 文件 | 用途 | 签名 |
| :-- | :-- | :-- |
| dist/Reloc-TrollStore.ipa | 巨魔直接装 | ldid -S Reloc/Support/Reloc-TrollStore.entitlements |
| dist/Reloc-Signed.ipa | 证书装（AltStore / SideStore / Sideloadly / ESign） | codesign --entitlements Reloc/Support/Reloc-Sideload.entitlements |
| dist/Reloc-Unsigned.ipa | 交给任意签名工具 | 无 |

构建脚本会在编译完成后用 `otool -l` 检查 AppIntents 的链接方式：

- `LC_LOAD_WEAK_DYLIB` → 正常，直接出包；
- `LC_LOAD_DYLIB`（强链接）→ 说明当前工具链没吃下 `-weak_framework`，
  脚本会**自动**加 `SWIFT_ACTIVE_COMPILATION_CONDITIONS=RELOC_DISABLE_APPINTENTS` 重编一次。
  这个宏会把整个 `RelocAppIntents.swift` 编译掉，二进制里彻底不出现 AppIntents，
  iOS 15 保证不闪退；代价是 16+ 上的快捷指令也没了。
- 未链接 → 正常。

想手动控制就在 xcodebuild 命令里自己加 `SWIFT_ACTIVE_COMPILATION_CONDITIONS=RELOC_DISABLE_APPINTENTS`。

巨魔包的关键授权是 platform-application——没有它，accessoryd 会拒绝进程的私有通道请求，
自签 MFi 身份也不会被放宽。证书包**不要**带 platform-application，否则签名工具会拒绝或装完打不开。

---

## 五、iOS 15 上的已知行为差异

1. **快捷指令（App Intents）不可用**：iOS 15 没有 AppIntents 框架，设置页里那 4 条快捷指令说明仍会显示，
   但系统「快捷指令」App 里不会出现这些动作。reloc://start / reloc://route / reloc://favorite
   / reloc://stop 四个 URL scheme **照常可用**，可以用「打开 URL」动作替代。
2. **sheet 高度**：iOS 15 没有 detents，路线目标 / 配速两个面板是全高弹出而不是半屏。
3. **tabBar 背景**：iOS 15 上地图页 tabBar 保留系统材质（16+ 是透明的）。
4. **动态岛**：iOS 15 设备本来就没有，开关不生效属于正常。
5. **定位刷新引导（PiP 悬浮倒计时）**：AVPictureInPictureController.ContentSource 在 15.0 就存在，
   功能可用；但 15 上 PiP 小窗圆角与尺寸和 16+ 略有差别。

---

## 六、排错

| 现象 | 检查 |
| :-- | :-- |
| 启动仍闪退 | otool -L Reloc.app/Reloc 里 AppIntents 应是 weak；确认没有用旧 project.yml 重新生成工程 |
| 按钮能点但一直 virtual_accessory_error | 看协议日志里的 virtual_accessory_probe_failed，把 detail 和 selector dump 发回来 |
| 日志出现 mfi_certificate_unavailable | 没有正版证书。把 certificate.p7b / identity.pk8 放到 app 容器的 Documents/MFi/ 后重启 App |
| 巨魔装完打不开 | 确认 IPA 里 Reloc.app/Reloc 已被 ldid -S 签过 platform-application，且没有残留 _CodeSignature |
| 证书版装完打不开 | 授权文件里别带 platform-application；用 Sideloadly / AltStore 让它自己注入授权更稳 |
