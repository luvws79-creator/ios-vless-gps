import SwiftUI

struct RulesView: View {
    @EnvironmentObject private var proxyManager: ProxyManager

    @State private var showingAddSheet = false
    @State private var matchType: RuleMatchType = .domainSuffix
    @State private var valueText = ""
    @State private var action: RuleAction = .direct

    var body: some View {
        List {
            Section {
                Picker("未命中规则的默认策略", selection: $proxyManager.ruleDefaultToProxy) {
                    Text("走代理（推荐）").tag(true)
                    Text("直连").tag(false)
                }
            } footer: {
                Text("匹配顺序自上而下。10.7.0.0/24 回环和私有局域网始终直连，不受规则影响。")
            }

            Section {
                if proxyManager.customRules.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("还没有自定义规则")
                            .font(.subheadline.weight(.medium))
                        Text("你可以点击右上角 + 添加，或一键载入常用直连预设（轻量规则，不会挤占 VPN 扩展内存）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                } else {
                    ForEach($proxyManager.customRules) { $rule in
                        HStack(spacing: 12) {
                            Toggle("", isOn: $rule.enabled)
                                .labelsHidden()

                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.value)
                                    .font(.body.monospaced())
                                    .lineLimit(1)
                                Text(rule.matchType.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            actionBadge(rule.action)
                        }
                    }
                    .onDelete(perform: proxyManager.deleteRules)
                    .onMove(perform: proxyManager.moveRules)
                }
            } header: {
                HStack {
                    Text("自定义规则（\(proxyManager.customRules.count)）")
                    Spacer()
                    if !proxyManager.customRules.isEmpty {
                        EditButton()
                            .font(.caption)
                    }
                }
            }

            Section("快捷操作") {
                Button {
                    proxyManager.loadStarterRules()
                } label: {
                    Label("载入常用直连预设（cn / 微信 / 淘宝 / Apple）", systemImage: "sparkles")
                }

                if !proxyManager.customRules.isEmpty {
                    Button(role: .destructive) {
                        proxyManager.clearRules()
                    } label: {
                        Label("清空全部自定义规则", systemImage: "trash")
                    }
                }
            }

            Section("关于规则集（.srs）") {
                Text("sing-box 1.12+ 已移除旧版 geoip/geosite。如后续需要全量国内 IP/域名分流，建议按需挂载精简远程 .srs 二进制规则集，并注意控制 Network Extension 内存低于约 50 MB。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("分流规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    valueText = ""
                    matchType = .domainSuffix
                    action = .direct
                    showingAddSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加规则")
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            addRuleSheet
        }
    }

    private func actionBadge(_ action: RuleAction) -> some View {
        let color: Color = {
            switch action {
            case .proxy: return .blue
            case .direct: return .green
            case .reject: return .red
            }
        }()

        return Text(action.title)
            .font(.caption.bold())
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
    }

    private var addRuleSheet: some View {
        NavigationStack {
            Form {
                Picker("匹配方式", selection: $matchType) {
                    ForEach(RuleMatchType.allCases) { type in
                        Text(type.title).tag(type)
                    }
                }

                TextField(matchType.placeholder, text: $valueText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())

                Picker("动作", selection: $action) {
                    ForEach(RuleAction.allCases) { act in
                        Text(act.title).tag(act)
                    }
                }
                .pickerStyle(.segmented)
            }
            .navigationTitle("新增分流规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showingAddSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        let trimmed = valueText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        proxyManager.addRule(
                            RoutingRule(matchType: matchType, value: trimmed, action: action)
                        )
                        showingAddSheet = false
                    }
                    .disabled(valueText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
