import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject private var proxyManager: ProxyManager
    @EnvironmentObject private var locationController: LocationController
    @EnvironmentObject private var pairService: PairOnDeviceService
    @EnvironmentObject private var ddiManager: DDIManager

    @State private var showingFileImporter = false
    @State private var pairingMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("iOS 27 自配对与配对文件") {
                    HStack {
                        Label("配对文件状态", systemImage: "key.fill")
                        Spacer()
                        Text(locationController.pairingFileExists ? "已就绪" : "未导入")
                            .foregroundStyle(locationController.pairingFileExists ? .green : .orange)
                            .fontWeight(.medium)
                    }

                    if pairService.isBusy {
                        Button(role: .destructive) {
                            pairService.cancel()
                        } label: {
                            Label("取消本机自配对", systemImage: "xmark.circle")
                        }
                    } else {
                        Button {
                            pairService.start {
                                locationController.refreshPairingState()
                            }
                        } label: {
                            Label("开始 iOS 27 本机自配对", systemImage: "person.badge.key")
                        }
                    }

                    if let pin = pairService.pin {
                        HStack {
                            Text("6 位配对码")
                            Spacer()
                            Text(pin)
                                .font(.title2.monospacedDigit().bold())
                                .foregroundStyle(Color.accentColor)
                                .textSelection(.enabled)
                        }
                    }

                    if let status = pairService.statusMessage {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        showingFileImporter = true
                    } label: {
                        Label("手动导入 pairingFile.plist", systemImage: "square.and.arrow.down")
                    }

                    if let pairingMessage {
                        Text(pairingMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("iOS 27 本机自配对步骤：")
                            .font(.caption.bold())
                        Text("1. 打开「设置 → 隐私与安全性 → 开发者模式」并启用。")
                        Text("2. 点击上方「开始 iOS 27 本机自配对」，然后在开发者模式内选择 VlessGPS 并输入配对码。")
                        Text("3. 修改锁屏密码或大版本升级系统后需重新配对。")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Section("开发者磁盘镜像（Cryptex1 DDI）") {
                    HStack {
                        Label("本地缓存状态", systemImage: "externaldrive.fill")
                        Spacer()
                        Text(ddiManager.isCached ? "已缓存" : "未下载")
                            .foregroundStyle(ddiManager.isCached ? .green : .orange)
                            .fontWeight(.medium)
                    }

                    if ddiManager.isWorking && ddiManager.progress > 0 && ddiManager.progress < 1 {
                        ProgressView(value: ddiManager.progress)
                    }

                    Text(ddiManager.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Button {
                        Task { await ddiManager.downloadAndCache() }
                    } label: {
                        Label(ddiManager.isCached ? "重新下载 Cryptex1 DDI" : "下载 Cryptex1 DDI", systemImage: "arrow.down.circle")
                    }
                    .disabled(ddiManager.isWorking)

                    Button {
                        Task { await ddiManager.mountIfNeeded() }
                    } label: {
                        Label("检查 / 挂载 DDI（需已开启隧道）", systemImage: "opticaldiscdrive")
                    }
                    .disabled(ddiManager.isWorking || !ddiManager.isCached || !locationController.pairingFileExists)
                }

                Section("sing-box 隧道参数") {
                    Stepper("MTU：\(proxyManager.tunMTU)", value: $proxyManager.tunMTU, in: 1200...1500, step: 20)

                    Picker("TUN 栈", selection: $proxyManager.tunStack) {
                        Text("gvisor（兼容性好）").tag("gvisor")
                        Text("system（内存更低）").tag("system")
                    }

                    HStack {
                        Text("远端 DoH DNS")
                        Spacer()
                        TextField("1.1.1.1", text: $proxyManager.remoteDNSServer)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                    }

                    HStack {
                        Text("直连 DNS")
                        Spacer()
                        TextField("223.5.5.5", text: $proxyManager.directDNSServer)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numbersAndPunctuation)
                            .textInputAutocapitalization(.never)
                    }
                }

                Section {
                    Toggle("断网防掉线（VPN 按需保持）", isOn: $proxyManager.keepAliveOnDemand)
                    Toggle("扩展内常驻 GPS（方案 A）", isOn: $locationController.keepInTunnelExtension)
                } footer: {
                    Text("开启「方案 A」后，DVT 定位心跳和路线定时器运行在 PacketTunnel 扩展内，切后台甚至划掉主 App 也不掉定位。实机测试时请观察下方剩余内存（总硬上限约 50 MB）。")
                }

                Section("回环与系统信息") {
                    LabeledContent("扩展剩余内存预算", value: proxyManager.extensionAvailableMemoryMB.map { String(format: "%.1f MB", $0) } ?? "未连接")
                    LabeledContent("扩展定位状态", value: proxyManager.extensionLocationStatus?.active == true ? "常驻模拟中" : "未激活")
                    LabeledContent("回环设备地址", value: SharedConfig.loopbackDeviceIP)
                    LabeledContent("虚拟网卡地址", value: SharedConfig.loopbackTunnelIP)
                    LabeledContent("RemotePairing 端口", value: "\(SharedConfig.remotePairingDefaultPort)")
                    LabeledContent("App Group", value: SharedConfig.appGroupID)
                }

                Section("注意事项") {
                    Label("仅在 Wi-Fi 下验证通过后，再测试移动数据模式。", systemImage: "wifi")
                    Label("iOS 27.0.1 请以 Apple 地图蓝点实际移动作为验收标准。", systemImage: "map")
                    Label("sing-box / VlessCore 基于 GPL-3.0-or-later 许可。", systemImage: "doc.text")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .navigationTitle("设置")
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.propertyList, .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    do {
                        try locationController.importPairingFile(from: url)
                        pairingMessage = "已成功导入配对文件到 App Group。"
                    } catch {
                        pairingMessage = "导入失败：\(error.localizedDescription)"
                    }
                case .failure(let error):
                    pairingMessage = "选择文件失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
