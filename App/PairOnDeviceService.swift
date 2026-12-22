import Darwin
import Foundation
import idevice
import UIKit
import UserNotifications

/// Runs iOS 27+ on-device self-pairing directly in the Main App using `idevice`'s split host API:
///   1. `pairable_host_prepare` generates host keys, service ID, and TXT record plist.
///   2. A real BSD TCP listening socket + `NetService` advertises `_remotepairing-pairable-host._tcp.`
///      on the local network (what Settings -> Privacy & Security -> Developer Mode discovers).
///   3. `Darwin.accept()` hands the connected socket fd straight to `pairable_host_accept_fd`.
///   4. When the 6-digit PIN callback fires, displays it both in-app and as a time-sensitive notification.
///   5. Saves the resulting RPPairing file via `rp_pairing_file_write` into the shared App Group (`0o600`).
@MainActor
final class PairOnDeviceService: ObservableObject {
    enum Phase: Equatable {
        case idle
        case advertising
        case connected
        case awaitingPIN(String)
        case succeeded
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var pin: String?
    @Published private(set) var statusMessage: String?

    private var netService: NetService?
    private var listenFD: Int32 = -1
    private var hostHandle: OpaquePointer?
    private var worker: Thread?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private let callbackBox = PairPINCallbackBox()
    private var cancelled = false

    var isBusy: Bool {
        switch phase {
        case .advertising, .connected, .awaitingPIN: return true
        default: return false
        }
    }

    func start(onSuccess: @escaping () -> Void) {
        guard !isBusy else { return }
        guard let pairingURL = SharedConfig.pairingFileURL else {
            phase = .failed("App Group 容器不可用，请检查签名配置。")
            return
        }

        cancelled = false
        pin = nil
        statusMessage = "正在准备自配对服务…"
        phase = .advertising
        callbackBox.owner = self

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        beginBackgroundTask()

        let hostName = "VlessGPS"
        let hostModel = "Mac17,7"
        var preparedHandle: OpaquePointer?
        var serviceIDPtr: UnsafeMutablePointer<CChar>?
        var txtDataPtr: UnsafeMutablePointer<UInt8>?
        var txtLen: UInt = 0
        var altIRK = [UInt8](repeating: 0, count: 16)

        let prepErr = hostName.withCString { nameC in
            hostModel.withCString { modelC in
                pairable_host_prepare(
                    nameC,
                    modelC,
                    false,
                    &preparedHandle,
                    &serviceIDPtr,
                    &txtDataPtr,
                    &txtLen,
                    &altIRK
                )
            }
        }

        if let prepErr {
            let msg = IdeviceTunnelSession.consumeError(prepErr)
            fail("初始化自配对主机失败：\(msg)")
            return
        }
        guard let preparedHandle, let serviceIDPtr else {
            fail("未返回 pairable_host 句柄")
            return
        }

        let serviceID = String(cString: serviceIDPtr)
        idevice_string_free(serviceIDPtr)

        var txtDict: [String: Data] = [:]
        if let txtDataPtr, txtLen > 0 {
            let plistData = Data(bytes: txtDataPtr, count: Int(txtLen))
            idevice_data_free(txtDataPtr, txtLen)
            if let decoded = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: String] {
                for (k, v) in decoded {
                    txtDict[k] = Data(v.utf8)
                }
            }
        }

        guard let (fd, port) = openListeningSocket() else {
            pairable_host_free(preparedHandle)
            fail("无法创建本地 TCP 监听端口")
            return
        }

        hostHandle = preparedHandle
        listenFD = fd

        let service = NetService(domain: "local.", type: "_remotepairing-pairable-host._tcp.", name: serviceID, port: Int32(port))
        service.setTXTRecord(NetService.data(fromTXTRecord: txtDict))
        service.publish()
        netService = service

        statusMessage = "已发布配对服务（端口 \(port)），请打开「设置 → 隐私与安全性 → 开发者模式」选择 VlessGPS。"

        let outputPath = pairingURL.path
        let box = callbackBox
        let capturedHandle = preparedHandle
        let capturedFD = fd

        worker = Thread { [weak self] in
            autoreleasepool {
                Self.acceptAndHandshake(
                    listenFD: capturedFD,
                    hostHandle: capturedHandle,
                    outputPath: outputPath,
                    box: box,
                    isCancelled: { [weak self] in self?.cancelled ?? true },
                    onComplete: { result in
                        DispatchQueue.main.async {
                            guard let self else { return }
                            switch result {
                            case .success:
                                self.pin = nil
                                self.phase = .succeeded
                                self.statusMessage = "自配对成功，配对文件已保存到 App Group。"
                                self.postNotification(title: "VlessGPS 配对成功", body: "配对文件已就绪，现在可以开启隧道并使用虚拟定位。")
                                self.cleanup()
                                onSuccess()
                            case .failure(let err):
                                if !self.cancelled {
                                    self.fail(err.localizedDescription)
                                }
                            }
                        }
                    }
                )
            }
        }
        worker?.name = "vlessgps.pairable-host"
        worker?.qualityOfService = .userInitiated
        worker?.start()
    }

    func cancel() {
        cancelled = true
        cleanup()
        phase = .idle
        pin = nil
        statusMessage = "已取消自配对。"
    }

    fileprivate func handlePIN(_ code: String) {
        pin = code
        phase = .awaitingPIN(code)
        statusMessage = "请在开发者模式中输入 6 位配对码：\(code)"
        postNotification(title: "VlessGPS 配对码", body: code, timeSensitive: true)
    }

    private func fail(_ message: String) {
        cleanup()
        pin = nil
        phase = .failed(message)
        statusMessage = message
    }

    private func cleanup() {
        netService?.stop()
        netService = nil
        if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
        if let hostHandle {
            pairable_host_free(hostHandle)
            self.hostHandle = nil
        }
        endBackgroundTask()
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "vlessgps.pairing") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func openListeningSocket() -> (Int32, UInt16)? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = in_addr_t(0) // INADDR_ANY
        addr.sin_port = 0 // ephemeral port

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 1) == 0 else {
            Darwin.close(fd)
            return nil
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else {
            Darwin.close(fd)
            return nil
        }
        return (fd, UInt16(bigEndian: boundAddr.sin_port))
    }

    private nonisolated static func acceptAndHandshake(
        listenFD: Int32,
        hostHandle: OpaquePointer,
        outputPath: String,
        box: PairPINCallbackBox,
        isCancelled: () -> Bool,
        onComplete: (Result<Void, Error>) -> Void
    ) {
        let clientFD = Darwin.accept(listenFD, nil, nil)
        guard clientFD >= 0 else {
            if !isCancelled() {
                onComplete(.failure(NSError(domain: "PairOnDevice", code: 1, userInfo: [NSLocalizedDescriptionKey: "等待系统连接被中断"])))
            }
            return
        }
        defer { Darwin.close(clientFD) }

        var outPairingFile: OpaquePointer?
        let err = pairable_host_accept_fd(
            hostHandle,
            clientFD,
            pairPINTrampoline,
            Unmanaged.passUnretained(box).toOpaque(),
            nil,
            &outPairingFile
        )
        if let err {
            let msg = IdeviceTunnelSession.consumeError(err)
            onComplete(.failure(NSError(domain: "PairOnDevice", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])))
            return
        }
        guard let outPairingFile else {
            onComplete(.failure(NSError(domain: "PairOnDevice", code: 3, userInfo: [NSLocalizedDescriptionKey: "配对完成但未返回配对文件"])))
            return
        }
        defer { rp_pairing_file_free(outPairingFile) }

        let parent = (outputPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)

        if let writeErr = outputPath.withCString({ rp_pairing_file_write(outPairingFile, $0) }) {
            let msg = IdeviceTunnelSession.consumeError(writeErr)
            onComplete(.failure(NSError(domain: "PairOnDevice", code: 4, userInfo: [NSLocalizedDescriptionKey: "保存配对文件失败：\(msg)"])))
            return
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputPath)
        onComplete(.success(()))
    }

    private func postNotification(title: String, body: String, timeSensitive: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if timeSensitive {
            content.interruptionLevel = .timeSensitive
        }
        let req = UNNotificationRequest(identifier: "vlessgps.pairing.\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}

final class PairPINCallbackBox: @unchecked Sendable {
    weak var owner: PairOnDeviceService?
}

private func pairPINTrampoline(pin: UnsafePointer<CChar>?, context: UnsafeMutableRawPointer?) {
    guard let pin, let context else { return }
    let value = String(cString: pin)
    let box = Unmanaged<PairPINCallbackBox>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async {
        box.owner?.handlePIN(value)
    }
}
