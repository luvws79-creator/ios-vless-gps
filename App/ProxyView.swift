import SwiftUI

struct ProxyView: View {
    @EnvironmentObject private var proxyManager: ProxyManager
    @EnvironmentObject private var locationController: LocationController

    @State private var showingImportSheet = false
    @State private var showingConfigPreview = false
    @State private var detailNode: VlessRealityNode?
    @State private var importText = ""
    @State private var importError: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    connectionHeroCard
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .listRowBackground(Color.clear)

                if let err = proxyManager.lastError {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.subheadline)
                    }
                }

                Section {
                    Picker("路由模式", selection: $proxyManager.routingMode) {
                        ForEach(RoutingMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    NavigationLink {
                        RulesView()
                    } label: {
                        HStack {
                            Label("分流规则", systemImage: "list.bullet.rectangle")
                            Spacer()
                            Text("\(proxyManager.customRules.filter(\.enabled).count) 条启用")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text(proxyManager.routingMode.subtitle)
                }

                Section {
                    if proxyManager.nodes.isEmpty {
                        ContentUnavailableView {
                            Label("暂无节点", systemImage: "tray")
                        } description: {
                            Text("点击右上角 + 导入 vless:// 链接（仅支持 TCP + REALITY + Vision）。")
                        }
                    } else {
                        ForEach(proxyManager.nodes) { node in
                            nodeRow(node)
                                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                    Button {
                                        Task { _ = await proxyManager.runLatencyTest(for: node) }
                                    } label: {
                                        Label("测试 (\(proxyManager.latencyTestMethod.title))", systemImage: "speedometer")
                                    }
                                    .tint(.blue)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        proxyManager.deleteNode(node)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                        }
                    }
                } header: {
                    HStack {
                        Text("节点列表（\(proxyManager.nodes.count)）")
                        Spacer()
                        Menu {
                            ForEach(LatencyTestMethod.allCases) { method in
                                Button {
                                    proxyManager.latencyTestMethod = method
                                } label: {
                                    if proxyManager.latencyTestMethod == method {
                                        Label("\(method.title)", systemImage: "checkmark")
                                    } else {
                                        Text(method.title)
                                    }
                                }
                            }
                        } label: {
                            Label(proxyManager.latencyTestMethod.title, systemImage: "line.3.horizontal.decrease.circle")
                                .font(.caption)
                                .textCase(nil)
                        }

                        Button {
                            Task { await proxyManager.testAllNodes() }
                        } label: {
                            Text("测速")
                                .font(.caption.weight(.medium))
                                .textCase(nil)
                        }
                        .disabled(proxyManager.nodes.isEmpty)
                    }
                }

                Section("调试工具") {
                    Button {
                        showingConfigPreview = true
                    } label: {
                        Label("预览生成的 sing-box JSON", systemImage: "doc.text.magnifyingglass")
                    }
                    .disabled(proxyManager.selectedNode == nil)

                    Button {
                        Task { await locationController.checkTunnelHealth() }
                    } label: {
                        Label("探测本机回环 \(SharedConfig.loopbackDeviceIP):\(SharedConfig.remotePairingDefaultPort)", systemImage: "antenna.radiowaves.left.and.right")
                    }

                    Button {
                        Task { await proxyManager.hotReloadNow() }
                    } label: {
                        Label("立即热重载配置（不中断回环）", systemImage: "arrow.clockwise")
                    }
                    .disabled(proxyManager.connectionState != .connected)
                }
            }
            .navigationTitle("VLESS 代理")
            .navigationDestination(item: $detailNode) { node in
                NodeDetailView(node: node)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        importError = nil
                        importText = ""
                        showingImportSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("导入节点")
                }
            }
            .sheet(isPresented: $showingImportSheet) {
                importSheet
            }
            .sheet(isPresented: $showingConfigPreview) {
                configPreviewSheet
            }
        }
    }

    private var connectionHeroCard: some View {
        let isActive = proxyManager.connectionState.isActive
        let isConnected = proxyManager.connectionState == .connected

        return VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(proxyManager.connectionState.title)
                        .font(.title3.bold())
                    Text(proxyManager.selectedNode?.name ?? "未选择节点")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Circle()
                    .fill(isConnected ? Color.green : (isActive ? Color.orange : Color.secondary.opacity(0.35)))
                    .frame(width: 12, height: 12)
            }

            Button {
                Task { await proxyManager.toggleConnection() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isActive ? "stop.fill" : "play.fill")
                    Text(isActive ? "断开统一隧道" : "启动统一隧道（代理 + 回环）")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(isActive ? .red : .accentColor)

            if let reloadStatus = proxyManager.reloadStatusText, isConnected {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise.circle")
                    Text(reloadStatus)
                    Spacer()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Label("回环 \(SharedConfig.loopbackDeviceIP)", systemImage: "arrow.triangle.2.circlepath")
                Spacer()
                Label("REALITY + Vision", systemImage: "lock.shield")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private func nodeRow(_ node: VlessRealityNode) -> some View {
        let isSelected = proxyManager.nodeID(node) == proxyManager.selectedNode.map(proxyManager.nodeID)
        let latency = proxyManager.latency(for: node)

        return HStack(spacing: 10) {
            Button {
                proxyManager.selectNode(node)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .font(.title3)

                    Text(node.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    latencyBadge(latency)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                detailNode = node
            } label: {
                Image(systemName: "info.circle")
                    .font(.body)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("查看节点详情")
        }
        .padding(.vertical, 2)
    }

    private func latencyBadge(_ result: LatencyResult) -> some View {
        let color: Color = {
            switch result {
            case .ms(let ms):
                if ms < 200 { return .green }
                if ms < 500 { return .orange }
                return .red
            case .timeout, .failed:
                return .red
            case .idle, .testing:
                return .secondary
            }
        }()

        return Group {
            if case .testing = result {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text(result.displayText)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(color)
            }
        }
        .frame(minWidth: 50, alignment: .trailing)
    }

    private var importSheet: some View {
        NavigationStack {
            Form {
                Section("粘贴 vless:// 分享链接") {
                    TextEditor(text: $importText)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 130)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                if let importError {
                    Section {
                        Text(importError)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }

                Section {
                    Button {
                        if let paste = UIPasteboard.general.string {
                            importText = paste
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                }
            }
            .navigationTitle("导入 VLESS 节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showingImportSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        do {
                            try proxyManager.importLink(importText)
                            showingImportSheet = false
                        } catch {
                            importError = error.localizedDescription
                        }
                    }
                    .disabled(importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var configPreviewSheet: some View {
        NavigationStack {
            ScrollView {
                Text(proxyManager.lastGeneratedConfig.isEmpty ? "暂无配置" : proxyManager.lastGeneratedConfig)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .textSelection(.enabled)
            }
            .navigationTitle("sing-box JSON")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingConfigPreview = false }
                }
            }
        }
    }
}
