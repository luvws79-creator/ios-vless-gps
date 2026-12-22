import Foundation

/// Downloads and caches the pinned iOS 26.4+ / iOS 27+ Cryptex1 DeveloperDiskImage
/// from `doronz88/DeveloperDiskImage` strictly inside the Main App process,
/// staging files in the shared App Group so `PacketTunnel` never buffers large downloads.
@MainActor
final class DDIManager: ObservableObject {
    static let pinnedCommit = "69c05aa371c3b85178bd293eea030a4bfb40b847"
    private static let requiredFiles = [
        "BuildManifest.plist",
        "Image.dmg",
        "Image.dmg.cryptex_info",
        "Image.dmg.root_hash",
        "Image.dmg.trustcache"
    ]

    @Published private(set) var isWorking = false
    @Published private(set) var statusText = "未下载"
    @Published private(set) var progress: Double = 0

    init() {
        refreshStatus()
    }

    var isCached: Bool {
        guard let dir = SharedConfig.ddiCryptexDirectoryURL else { return false }
        let fm = FileManager.default
        return Self.requiredFiles.allSatisfy {
            fm.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    func refreshStatus() {
        if isCached {
            statusText = "已缓存 Cryptex1 DDI（可直接挂载）"
        } else {
            statusText = "未下载（首次挂载 DDI 前需联网下载一次）"
        }
    }

    func downloadAndCache() async {
        guard !isWorking else { return }
        guard let dir = SharedConfig.ddiCryptexDirectoryURL else {
            statusText = "App Group 容器不可用，请检查签名配置。"
            return
        }

        isWorking = true
        progress = 0
        defer { isWorking = false }

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let base = "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/\(Self.pinnedCommit)/PersonalizedImages/Xcode_iOS_DDI_Cryptex/"

            for (index, fileName) in Self.requiredFiles.enumerated() {
                statusText = "正在下载 \(fileName)（\(index + 1)/\(Self.requiredFiles.count)）…"
                guard let url = URL(string: base + fileName) else {
                    throw URLError(.badURL)
                }
                let (tempURL, response) = try await URLSession.shared.download(from: url)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                let destination = dir.appendingPathComponent(fileName)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: tempURL, to: destination)
                progress = Double(index + 1) / Double(Self.requiredFiles.count)
            }
            statusText = "已缓存 Cryptex1 DDI（全部 \(Self.requiredFiles.count) 个文件）"
        } catch {
            statusText = "下载失败：\(error.localizedDescription)"
        }
    }

    func mountIfNeeded() async {
        guard !isWorking else { return }
        guard let pairingURL = SharedConfig.pairingFileURL,
              FileManager.default.fileExists(atPath: pairingURL.path) else {
            statusText = "请先完成自配对或导入 pairingFile.plist"
            return
        }
        guard let ddiDir = SharedConfig.ddiCryptexDirectoryURL, isCached else {
            statusText = "请先下载 Cryptex1 DDI 文件"
            return
        }

        isWorking = true
        statusText = "正在通过回环隧道检查/安装 DDI…"
        defer { isWorking = false }

        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try IdeviceTunnelSession.ensureCryptexDDIMounted(
                    pairingPath: pairingURL.path,
                    ddiDir: ddiDir
                )
            }.value
            statusText = result
        } catch {
            statusText = "挂载失败：\(error.localizedDescription)"
        }
    }
}
