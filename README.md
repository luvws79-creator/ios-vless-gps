# ios-vless-gps

一个面向 iOS（iOS 27+ 本机自配对 + 付费 Apple Developer 账号签名）的一体化代理与虚拟定位项目（**方案 A：扩展常驻保活架构**）：
- **代理核心**：自定义极简 `go-core/`（`sing-box v1.13.9` → `VlessCore.xcframework`），仅编译 `tun`、`vless`（`TCP + REALITY + xtls-rprx-vision`）、`direct`、`block` 与 `udp`/`https`/`local` DNS（`GOMEMLIMIT=22MiB` + `debug.SetGCPercent(50)`）
- **单 reader 回环反射**：`go-core/loopback.go` 的 `loopbackTun` 在唯一的 `utun` 读写循环内直接反射 `10.7.0.1` ↔ `10.7.1.1`，无双 reader 竞争
- **GPS 模拟（方案 A）**：`TunnelLocationKeeper` 在 **`PacketTunnel` 扩展内**通过 `jkcoxson/idevice` FFI（固定提交 `49e95846aede47a819177fcd51fcfbf92f1087a1`）常驻维护 DVT 定位会话、25s 心跳与路线定时器，切后台或划掉主 App 也不掉定位；**DDI 下载/缓存、自配对、地图与 UI 留在主 App**
- **iOS 27 本机自配对 & Cryptex1 DDI**：`PairOnDeviceService` 使用 `pairable_host_prepare` + Bonjour `_remotepairing-pairable-host._tcp.` + `pairable_host_accept_fd` 生成 `pairingFile.plist`（`0o600`）；`DDIManager` 从固定提交的 `doronz88/DeveloperDiskImage`（`69c05aa3`）下载并缓存 Cryptex1 DDI，通过 `cryptexd` 检查/挂载
- **真 `Connect` 测速**：`NodeLatencyTester` 在未连本节点时调用 `VlesscoreTestNodeURL` 启动无头 `sing-box` `URLTest` 请求 `https://www.gstatic.com/generate_204`，真正验证 `VLESS + REALITY + Vision` 连通性

---

## 目录结构

```text
ios-vless-gps/
├── go-core/                        # 极简 sing-box v1.13.9 Go 核心（gomobile -> VlessCore.xcframework）
│   ├── go.mod / go.sum
│   ├── registry.go                 # 仅注册 tun / vless / direct / block / udp+https+local DNS
│   ├── loopback.go                 # 单 reader loopbackTun（10.7.0.1 <-> 10.7.1.1，兼容 Darwin 4 字节头）
│   ├── platform.go                 # NEPacketTunnelProvider PlatformInterface + defaultInterfaceMonitor
│   ├── core.go                     # SetMemoryLimit/CheckConfig/Start/Reload/Stop/ResetNetwork/TestNodeURL
│   ├── tun_fd_darwin.go            # utun fd 扫描兜底与接口名读取
│   ├── loopback_test.go            # 回环反射单元测试
│   └── config_test.go              # 校验 Python 生成器 / 规则模式 / 无头 URLTest 配置
├── Shared/
│   ├── SharedConfig.swift          # App Group、sharedDefaults、10.7.x.x 地址、DDI 目录
│   ├── TunnelIPC.swift             # 主 App ↔ 扩展类型安全 IPC（状态/热重载/定位/内存遥测）
│   ├── IdeviceBridge.swift         # jkcoxson/idevice C FFI 封装（DVT 定位 + cryptexd DDI）
│   ├── RoutingModels.swift         # 规则/全局/直连模式与自定义分流规则模型
│   ├── VlessLinkParser.swift       # vless:// 链接严格解析（仅 TCP + REALITY + xtls-rprx-vision）
│   └── SingBoxConfigBuilder.swift  # 极简 sing-box 1.12–1.14 JSON 与无头测速 JSON 生成
├── PacketTunnel/
│   ├── Info.plist / PacketTunnel.entitlements
│   ├── LoopbackReflector.swift     # Swift 侧回环工具
│   ├── TunnelLocationKeeper.swift  # 方案 A：扩展内常驻 DVT 心跳/路线播放器与内存保护
│   └── PacketTunnelProvider.swift  # 统一隧道入口（VlessCore + NWPathMonitor 物理网卡更新 + IPC）
├── App/
│   ├── Info.plist / VlessGPS.entitlements
│   ├── VlessGPSApp.swift           # @main SwiftUI 入口
│   ├── ContentView.swift           # 底部三栏 TabView（代理 / 定位 / 设置）+ IPC 桥接
│   ├── PairOnDeviceService.swift   # iOS 27 本机自配对（Bonjour + BSD socket + PIN 通知）
│   ├── DDIManager.swift            # Cryptex1 DDI 下载/缓存/挂载管理器
│   ├── ProxyManager.swift          # 节点与规则持久化、测速调度、On Demand、扩展遥测
│   ├── ProxyView.swift             # 代理开关、模式切换、极简节点列表（名称+延迟+详情+左右滑）
│   ├── NodeDetailView.swift        # 节点详情编辑页（单独 TCP/ICMP/Connect 测速、复制链接、删除）
│   ├── NodeLatencyTester.swift     # TCP / ICMP（Darwin SOCK_DGRAM）/ Connect（VlessCore URLTest / 204）
│   ├── RulesView.swift             # 自定义分流规则增删改查、排序与预设载入
│   ├── LocationController.swift    # 定位控制器（默认扩展常驻方案 A，保留主 App 方案 B 回退）
│   ├── LocationView.swift          # MapKit 选点、地点搜索、路线打点与摇杆叠加层
│   ├── JoystickPad.swift           # 360° 虚拟摇杆组件
│   └── SettingsView.swift          # 本机自配对、DDI 管理、参数设置、方案 A 开关与扩展内存显示
├── Vendor/idevice/
│   └── module.modulemap            # Swift `import idevice` 模块定义（.a 和 .h 由脚本生成）
├── project.yml                     # XcodeGen 工程描述（VlessGPS + PacketTunnel）
├── scripts/
│   ├── build_vlesscore.sh          # macOS 编译 Frameworks/VlessCore.xcframework
│   ├── build_idevice_xcframework.sh# macOS 编译精简 Vendor/idevice/libidevice_ffi.a + idevice.h
│   └── build_libbox.sh             # 备用：上游 Libbox 编译脚本
├── tools/
│   ├── vless_to_singbox.py         # Linux/macOS 可直接运行的配置转换测试工具
│   └── test_vless_to_singbox.py    # 单元测试
└── .github/workflows/
    └── ios-build.yml               # Ubuntu 测试 + macos-latest 自动编译 VlessGPS-unsigned.ipa
```

---

## GitHub Actions 自动构建（未签名 IPA）

每次推送到 `main` 会触发两个 Job：
1. `check-config-tools`（`ubuntu-latest`）：运行 Python 单元测试、`bash -n`、`go test -v -tags with_gvisor,with_utls ./...`。
2. `build-unsigned-ipa`（`macos-latest`）：编译 `Frameworks/VlessCore.xcframework` 和精简版 `Vendor/idevice/libidevice_ffi.a` + `idevice.h`，执行 `xcodegen generate`，以 `CODE_SIGNING_ALLOWED=NO` 编译 `Release-iphoneos`，打包并上传 `VlessGPS-unsigned.ipa` Artifact。

---

## 在 Mac + Xcode 上签名与实机安装

> **权限前提**：需要 **付费 Apple Developer 账号（\$99/年）** 以启用 `com.apple.developer.networking.networkextension`（`packet-tunnel-provider`）和 App Groups。

```bash
# 1) 编译两个核心依赖
./scripts/build_vlesscore.sh
./scripts/build_idevice_xcframework.sh

# 2) 用 XcodeGen 生成 Xcode 工程
brew install xcodegen
xcodegen generate
open VlessGPS.xcodeproj
```

打开 Xcode 后：
1. 将 `VlessGPS` 和 `PacketTunnel` 两个 Target 的 Bundle ID、`DEVELOPMENT_TEAM` 与 App Group（`group.com.example.vlessgps`）改成你的账号值，并同步修改 `Shared/SharedConfig.swift` 与两个 `.entitlements` 文件。
2. 真机安装后：
   - 开启 **设置 → 隐私与安全性 → 开发者模式**。
   - 在本 App **设置** 页点击「开始 iOS 27 本机自配对」，在开发者模式中选择 `VlessGPS` 并输入 6 位配对码。
   - 点击「下载 Cryptex1 DDI」，开启隧道后再点击「检查 / 挂载 DDI」。
   - iOS 27.0.1 请以 **Apple 地图蓝点实际移动** 或 `isSimulatedBySoftware == true` 作为最终验收标准。

---

## 本地快速验证（Linux / macOS）

```bash
python3 -m unittest discover -s tools -p "test_*.py" -v
go -C go-core test -v -tags with_gvisor,with_utls ./...
```

---

## 许可说明

- `sing-box` 基于 **GPL-3.0-or-later** 许可；若向外分发二进制安装包，需遵守 GPL 源码公开义务。
- `jkcoxson/idevice` 与 `doronz88/DeveloperDiskImage` 按其各自仓库许可使用，本项目默认固定提交 SHA 以避免 API 破坏性变更。
