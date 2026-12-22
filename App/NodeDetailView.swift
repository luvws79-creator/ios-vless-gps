import SwiftUI

struct NodeDetailView: View {
    @EnvironmentObject private var proxyManager: ProxyManager
    @Environment(\.dismiss) private var dismiss

    let originalNode: VlessRealityNode

    @State private var name: String
    @State private var host: String
    @State private var portText: String
    @State private var uuid: String
    @State private var serverName: String
    @State private var fingerprint: String
    @State private var publicKey: String
    @State private var shortID: String

    @State private var perMethodResults: [LatencyTestMethod: LatencyResult] = [:]
    @State private var copiedNotice = false
    @State private var saveError: String?

    init(node: VlessRealityNode) {
        self.originalNode = node
        _name = State(initialValue: node.name)
        _host = State(initialValue: node.host)
        _portText = State(initialValue: String(node.port))
        _uuid = State(initialValue: node.uuid)
        _serverName = State(initialValue: node.serverName)
        _fingerprint = State(initialValue: node.fingerprint)
        _publicKey = State(initialValue: node.publicKey)
        _shortID = State(initialValue: node.shortID)
    }

    var body: some View {
        Form {
            Section("延迟测试") {
                ForEach(LatencyTestMethod.allCases) { method in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(method.title)
                                .font(.body.weight(.medium))
                            Text(method.description)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        latencyLabel(for: perMethodResults[method] ?? .idle)
                        Button("测速") {
                            Task { await runTest(method: method) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            Section("基本信息") {
                TextField("备注名称", text: $name)
                TextField("服务器地址", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                TextField("端口", text: $portText)
                    .keyboardType(.numberPad)
                    .font(.body.monospaced())
                TextField("UUID", text: $uuid)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
                LabeledContent("传输 / 流控", value: "TCP / \(originalNode.flow)")
            }

            Section("REALITY 配置") {
                TextField("SNI (server_name)", text: $serverName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                TextField("uTLS 指纹 (fp)", text: $fingerprint)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                TextField("Public Key (pbk)", text: $publicKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
                TextField("Short ID (sid)", text: $shortID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
            }

            if let saveError {
                Section {
                    Text(saveError)
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }

            Section {
                Button {
                    saveChanges()
                } label: {
                    Label("保存修改", systemImage: "checkmark.circle")
                }

                Button {
                    proxyManager.selectNode(currentDraftNode() ?? originalNode)
                } label: {
                    Label("设为当前节点", systemImage: "paperplane")
                }

                Button {
                    let link = proxyManager.exportVlessLink(for: currentDraftNode() ?? originalNode)
                    UIPasteboard.general.string = link
                    copiedNotice = true
                } label: {
                    Label(copiedNotice ? "已复制 vless:// 链接" : "复制 vless:// 链接", systemImage: "doc.on.doc")
                }

                Button(role: .destructive) {
                    proxyManager.deleteNode(originalNode)
                    dismiss()
                } label: {
                    Label("删除节点", systemImage: "trash")
                }
            }
        }
        .navigationTitle(name.isEmpty ? "节点详情" : name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func latencyLabel(for result: LatencyResult) -> some View {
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
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(color)
            }
        }
        .frame(minWidth: 58, alignment: .trailing)
    }

    private func runTest(method: LatencyTestMethod) async {
        perMethodResults[method] = .testing
        let target = currentDraftNode() ?? originalNode
        let res = await proxyManager.runLatencyTest(for: target, method: method)
        perMethodResults[method] = res
    }

    private func currentDraftNode() -> VlessRealityNode? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUUID = uuid.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSNI = serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPBK = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty,
              !trimmedUUID.isEmpty,
              !trimmedSNI.isEmpty,
              !trimmedPBK.isEmpty,
              let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(port) else {
            return nil
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFP = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        return VlessRealityNode(
            name: trimmedName.isEmpty ? "\(trimmedHost):\(port)" : trimmedName,
            host: trimmedHost,
            port: port,
            uuid: trimmedUUID,
            serverName: trimmedSNI,
            fingerprint: trimmedFP.isEmpty ? "chrome" : trimmedFP,
            publicKey: trimmedPBK,
            shortID: shortID.trimmingCharacters(in: .whitespacesAndNewlines),
            flow: originalNode.flow
        )
    }

    private func saveChanges() {
        guard let updated = currentDraftNode() else {
            saveError = "请检查服务器地址、端口（1-65535）、UUID、SNI 和 Public Key 是否有效。"
            return
        }
        saveError = nil
        proxyManager.updateNode(originalNode, with: updated)
        dismiss()
    }
}
