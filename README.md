# ios-vless-gps

一个用于 iOS（iOS 27+ 自配对 + 付费开发者账号签名）的一体化最小骨架项目（**方案 A：扩展常驻保活架构**）：
- **代理核心**：`sing-box`（`Libbox.xcframework`），仅面向 `VLESS + TCP + REALITY + Vision`（`GOMEMLIMIT=22MiB`）
- **GPS 模拟（方案 A）**：`TunnelLocationKeeper` 在 **`PacketTunnel` 扩展内**常驻维护精简 `idevice` DVT 会话、心跳与路线定时器，切后台或划掉主 App 也不掉定位；**DDI 下载/缓存、地图与 UI 仍留在主 App**
- **统一隧道**：单个 `NEPacketTunnelProvider`，同时处理本机回环（`10.7.0.1` ↔ `10.7.1.1`）、公网 VLESS 代理、内存水位保护（`os_proc_available_memory()`）和热重载/定位 IPC

---

## 目录结构

```text
ios-vless-gps/
├── Shared/
│   ├── SharedConfig.swift          # App Group、sharedDefaults、10.7.x.x 回环地址常量
│   ├── TunnelIPC.swift             # 主 App ↔ 扩展类型安全 IPC（状态/热重载/定位/内存遥测）
│   ├── RoutingModels.swift         # 规则/全局/直连模式与自定义分流规则模型
│   ├── VlessLinkParser.swift       # vless:// 链接严格解析（仅 TCP + REALITY + xtls-rprx-vision）
│   └── SingBoxConfigBuilder.swift  # 极简 sing-box 1.12–1.14 JSON 配置生成（含分流与 DNS 对齐）
├── PacketTunnel/
│   ├── LoopbackReflector.swift     # IPv4 10.7.0.1 ↔ 10.7.1.1 回环反射器
│   ├── TunnelLocationKeeper.swift  # 方案 A：扩展内常驻 DVT 心跳/路线播放器与内存保护
│   └── PacketTunnelProvider.swift  # 统一隧道入口（GOMEMLIMIT=22MiB、NWPathMonitor、IPC）
├── App/
│   ├── VlessGPSApp.swift           # @main SwiftUI 入口
│   ├── ContentView.swift           # 底部三栏 TabView（代理 / 定位 / 设置）+ IPC 桥接
│   ├── ProxyManager.swift          # 节点与规则持久化、测速调度、On Demand、扩展遥测
│   ├── ProxyView.swift             # 代理开关、模式切换、极简节点列表（名称+延迟+详情+左右滑）
│   ├── NodeDetailView.swift        # 节点详情编辑页（单独 TCP/ICMP/Connect 测速、复制链接、删除）
│   ├── NodeLatencyTester.swift     # TCP / ICMP（Darwin SOCK_DGRAM）/ Connect（gstatic 204）测速
│   ├── RulesView.swift             # 自定义分流规则增删改查、排序与预设载入
│   ├── LocationController.swift    # 定位控制器（默认走扩展常驻 IPC，保留主 App 回退开关）
│   ├── LocationView.swift          # MapKit 选点、地点搜索、路线打点与摇杆叠加层
│   ├── JoystickPad.swift           # 360° 虚拟摇杆组件
│   └── SettingsView.swift          # 自配对引导、参数设置、方案 A 开关与扩展剩余内存显示
├── scripts/
│   ├── build_libbox.sh             # macOS 编译精简 Libbox.xcframework
│   └── build_idevice_xcframework.sh# macOS 编译精简 jkcoxson/idevice 静态库与头文件
├── tools/
│   ├── vless_to_singbox.py         # Linux/macOS 可直接运行的配置转换测试工具
│   └── test_vless_to_singbox.py    # 单元测试
└── .github/workflows/
    └── ios-build.yml               # 基础 CI 校验与 macOS 构建模板
```

---

## 在 Mac + Xcode 上跑起来的顺序

### 1. 编译两个核心库
在 macOS 上运行：

```bash
# 1) 编译精简版 Libbox.xcframework（建议固定到具体的 release tag，如 v1.12.12）
SINGBOX_REF=v1.12.12 ./scripts/build_libbox.sh

# 2) 编译精简 idevice FFI 静态库（建议固定 commit SHA，并用 IDEVICE_FEATURES 裁剪体积/内存）
IDEVICE_REF=<commit-sha> ./scripts/build_idevice_xcframework.sh
```

> 说明：`sing-box` / `libbox` 使用 **GPL-3.0-or-later** 协议；仅自用无影响，若向外分发安装包需遵守 GPL 源码公开义务。

### 2. 创建 Xcode 工程并配置签名权限
1. 新建 iOS App Target（主 App）和 **Network Extension (Packet Tunnel)** Target。
2. 两个 Target 都用你的**付费 Apple Developer 账号**签名，并勾选：
   - **Network Extensions** → `Packet Tunnel`
   - **App Groups** → 改成你自己的 Group ID（同步修改 `Shared/SharedConfig.swift`）
3. 链接产物（方案 A）：
   - `PacketTunnel` Target 链接 `Frameworks/Libbox.xcframework` **和** 精简版 `Frameworks/idevice/libidevice_ffi.a`（引入 `idevice.h` / `plist.h` / `module.modulemap`）。
   - 如果想测试方案 B 回退模式（把定位放回主 App），再把 `libidevice_ffi.a` 也链接到主 App Target，并在设置页关闭「扩展内常驻 GPS（方案 A）」。

### 3. 分阶段联调（推荐 MVP 顺序）
1. **先测单回环 VPN**：先不接 `Libbox`，让 `PacketTunnelProvider` 跑 `startLoopbackPumpIfStandalone()`，用主 App 的 `LocationController.probeLoopbackTunnel()` 探测 `10.7.0.1:49152` 是否连通。
2. **再接 `Libbox` 统一分流**：
   - ⚠️ **不要**同时有两个地方调用 `packetFlow.readPackets`。
   - 推荐做法：在 Go 侧包一层 `utun` fd 读写或 `sing-tun` 入口，拦截目的 IP 为 `10.7.0.1` 的包直接回环反射，其余流量交给 `sing-box`。
   - 把 `GOMEMLIMIT` 设为 `22MiB` 左右（为精简版 `idevice` 定位保活预留内存余量），避免大流量下触发 iOS 扩展 ~50 MB Jetsam。
3. **接入 `idevice` 自配对与定位**：
   - iOS 27 在“设置 → 隐私与安全性 → 开发者模式”完成自配对，保存 `pairingFile.plist` 到 App Group。
   - 依次完成 RemotePairing 隧道、DDI 挂载、`location_simulation_set` / `location_simulation_clear`。
   - *实机验收提示*：部分 iOS 27.0.1 反馈过接口返回成功但地图蓝点未移动的情况，验收时以 **Apple 地图蓝点实际移动** 或 `isSimulatedBySoftware == true` 为准。

---

## 本地快速验证配置转换工具

在 Linux 或 macOS 上可直接运行：

```bash
python3 -m unittest discover -s tools -p "test_*.py" -v
python3 tools/vless_to_singbox.py 'vless://11111111-2222-3333-4444-555555555555@example.com:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.microsoft.com&fp=chrome&pbk=YOUR_PBK&sid=abcd&type=tcp#Test'
```

如本机装有 `sing-box` CLI，还可以直接管道校验生成的 JSON：

```bash
python3 tools/vless_to_singbox.py '<your-vless-link>' > /tmp/cfg.json && sing-box check -c /tmp/cfg.json
```
