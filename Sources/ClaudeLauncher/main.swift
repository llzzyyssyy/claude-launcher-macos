import AppKit
import Darwin
import Foundation
import QuartzCore
import SwiftUI

// MARK: - Command execution

struct CommandResult {
    let status: Int32
    let output: String
}

private final class PipeBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

enum Shell {
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 20) -> CommandResult {
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = outPipe
        process.standardError = errPipe
        // A private /dev/null handle. The shared FileHandle.nullDevice can be
        // closed by Process and then break later launches.
        if let nullInput = FileHandle(forReadingAtPath: "/dev/null") {
            process.standardInput = nullInput
        }

        let output = PipeBuffer()
        let errors = PipeBuffer()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            output.append(outPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errors.append(errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.closeFile()
            errPipe.fileHandleForReading.closeFile()
            _ = group.wait(timeout: .now() + 1)
            return CommandResult(status: -1, output: error.localizedDescription)
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if process.isRunning {
            process.terminate()
            Thread.sleep(forTimeInterval: 0.2)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        _ = group.wait(timeout: .now() + 2)
        let text = String(data: output.snapshot() + errors.snapshot(), encoding: .utf8) ?? ""
        return CommandResult(status: process.terminationStatus, output: text)
    }

    /// Launch a GUI app without capturing its output. `open` otherwise stays alive
    /// because the new app inherits the pipes, and killing it looks like a failed launch.
    static func launch(_ executable: String, _ arguments: [String], timeout: TimeInterval = 5) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let nullInput = FileHandle(forReadingAtPath: "/dev/null") {
            process.standardInput = nullInput
        }
        if let nullOutput = FileHandle(forWritingAtPath: "/dev/null") {
            process.standardOutput = nullOutput
            process.standardError = nullOutput
        }
        do {
            try process.run()
        } catch {
            return -1
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if process.isRunning {
            process.terminate()
            Thread.sleep(forTimeInterval: 0.2)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - Local HTTP over a Unix socket

enum UnixSocketHTTP {
    struct Result {
        let status: Int
        let body: String
    }

    static func send(
        socketPath: String,
        method: String,
        path: String,
        body: Data?,
        bearer: String?,
        timeout: TimeInterval
    ) -> Result? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 { return nil }
        defer { close(fd) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let copied = socketPath.withCString { source -> Bool in
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                guard let base = buffer.baseAddress, socketPath.utf8.count < buffer.count else { return false }
                _ = strlcpy(base.assumingMemoryBound(to: CChar.self), source, buffer.count)
                return true
            }
        }
        guard copied else { return nil }

        var time = timeval()
        time.tv_sec = time_t(max(1, Int(timeout)))
        time.tv_usec = 0
        let timeSize = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &time, timeSize)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &time, timeSize)
        var noSignal: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))

        let connected = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                Darwin.connect(fd, sock, socklen_t(MemoryLayout<sockaddr_un>.stride))
            }
        }
        guard connected == 0 else { return nil }

        var header = "\(method) \(path) HTTP/1.0\r\nHost: localhost\r\nAccept: application/json\r\nConnection: close\r\n"
        if let bearer, isSafeToken(bearer) {
            header += "Authorization: Bearer \(bearer)\r\n"
        }
        var payload = Data(header.utf8)
        if let body {
            payload.append(Data("Content-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8))
            payload.append(body)
        } else {
            payload.append(Data("\r\n".utf8))
        }
        guard writeAll(fd: fd, data: payload) else { return nil }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while response.count < 262_144 {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                response.append(buffer, count: count)
            } else {
                break
            }
        }
        guard let text = String(data: response, encoding: .utf8),
              let message = HTTPMessage.split(text) else { return nil }
        return Result(status: message.status, body: message.body)
    }

    private static func isSafeToken(_ token: String) -> Bool {
        !token.isEmpty && !token.contains("\n") && !token.contains("\r") && !token.contains(" ")
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var sent = 0
            while sent < raw.count {
                let count = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if count <= 0 { return false }
                sent += count
            }
            return true
        }
    }
}

private func pathExists(_ path: String) -> Bool {
    path.withCString { pointer in
        var info = Darwin.stat()
        return lstat(pointer, &info) == 0
    }
}

// MARK: - Log

enum LauncherLog {
    private static let lock = NSLock()
    static let displayPath = "~/Library/Logs/ClaudeLauncher/launcher.log"

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ClaudeLauncher/launcher.log")
    }

    static func write(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        var line = LogRedactor.redact(message).replacingOccurrences(of: "\n", with: " ")
        if line.count > 1000 {
            line = String(line.prefix(1000)) + "…"
        }
        let text = "\(stamp) \(line)\n"
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            if let data = text.data(using: .utf8) {
                try handle.write(contentsOf: data)
            }
        } catch {
            // A log failure must not stop the launch flow.
        }
    }
}

// MARK: - IP detection

struct IPCheckResult {
    let trace: TraceResult
    let countryName: String

    var locationDisplay: String {
        countryName
    }
}

enum IPDetector {
    private static func synchronousRequest(_ request: URLRequest, timeout: TimeInterval) -> (Data?, Error?) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration)
        let semaphore = DispatchSemaphore(value: 0)
        var receivedData: Data?
        var receivedError: Error?
        let task = session.dataTask(with: request) { data, _, error in
            receivedData = data
            receivedError = error
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 2) == .timedOut {
            task.cancel()
            return (nil, NSError(domain: "ClaudePrep", code: 1, userInfo: [NSLocalizedDescriptionKey: "检测请求超时"]))
        }
        session.invalidateAndCancel()
        return (receivedData, receivedError)
    }

    static func detect() -> Result<IPCheckResult, Error> {
        guard let traceURL = URL(string: "https://claude.ai/cdn-cgi/trace") else {
            return .failure(NSError(domain: "ClaudePrep", code: 2, userInfo: [NSLocalizedDescriptionKey: "检测地址无效"]))
        }
        var traceRequest = URLRequest(url: traceURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        traceRequest.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        traceRequest.setValue(LauncherVersion.userAgent, forHTTPHeaderField: "User-Agent")
        let (traceData, traceError) = synchronousRequest(traceRequest, timeout: 12)
        if let traceError { return .failure(traceError) }
        guard let traceData,
              let traceText = String(data: traceData, encoding: .utf8),
              let trace = TraceParser.parse(traceText) else {
            return .failure(NSError(domain: "ClaudePrep", code: 3, userInfo: [NSLocalizedDescriptionKey: "未能从 Claude 读取出口 IP 和地区"]))
        }

        return .success(IPCheckResult(trace: trace, countryName: countryName(for: trace.countryCode)))
    }

    static func countryName(for code: String) -> String {
        Locale(identifier: "zh_CN").localizedString(forRegionCode: code.uppercased()) ?? code.uppercased()
    }
}

// MARK: - Clash Verge service mode

enum ClashController {
    struct SilenceResult {
        var notes: [String] = []
        var ports: Set<Int> = []
        var sawClash = false
    }

    private static let vergePorts: Set<Int> = [7890, 7891, 7892, 7893, 7897, 7898, 7899]

    static func silence() -> SilenceResult {
        var result = SilenceResult()
        let discovered = configFiles()
        let secrets = discovered.secrets
        let sockets = candidateSockets(extra: discovered.sockets)
        if sockets.isEmpty {
            LauncherLog.write("clash controller socket not found")
            return result
        }
        for socket in sockets {
            silence(socket: socket, secrets: secrets, into: &result)
        }
        result.notes = uniqueStrings(result.notes)
        result.ports.formUnion(result.sawClash ? vergePorts : [])
        return result
    }

    static func capturePresent() -> Bool {
        let parts = [
            Shell.run("/sbin/ifconfig", ["-a"], timeout: 5).output,
            Shell.run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: 5).output,
            Shell.run("/usr/sbin/netstat", ["-rn", "-f", "inet6"], timeout: 5).output,
            Shell.run("/sbin/route", ["-n", "get", "default"], timeout: 5).output
        ]
        return NetworkAudit.hasClashCapture(in: parts.joined(separator: "\n"))
    }

    /// Read-only snapshot taken before Clash is quit, so a sidecar core can still report TUN.
    static func inspect() -> (tunEnabled: Bool, serviceMode: Bool, sawCore: Bool) {
        let discovered = configFiles()
        var tunOn = false
        var serviceMode = false
        var sawCore = false
        for socket in candidateSockets(extra: discovered.sockets) {
            guard let enabled = tunEnabled(on: socket, secrets: discovered.secrets) else { continue }
            sawCore = true
            if enabled { tunOn = true }
            if socket.contains("clash-verge-service") { serviceMode = true }
        }
        LauncherLog.write("clash inspect core=\(sawCore) tun=\(tunOn) service=\(serviceMode)")
        return (tunOn, serviceMode, sawCore)
    }

    /// Turn TUN back on through the same local controller used to turn it off. Bounded; never waits forever.
    static func enableTun() -> Result<String, Error> {
        let deadline = Date().addingTimeInterval(15)
        var patched = false
        while Date() < deadline {
            if capturePresent() { return .success("已恢复 Clash TUN") }
            if !patched {
                let discovered = configFiles()
                for socket in candidateSockets(extra: discovered.sockets) {
                    guard let access = openController(socket: socket, secrets: discovered.secrets) else { continue }
                    let body = Data(ClashRuntimeParser.enableTunBody.utf8)
                    let response = UnixSocketHTTP.send(socketPath: socket, method: "PATCH", path: "/configs", body: body, bearer: access.bearer, timeout: 5)
                    if let response, (200..<300).contains(response.status) {
                        patched = true
                        LauncherLog.write("clash tun enable requested \(socket)")
                    } else {
                        LauncherLog.write("clash tun enable failed status=\(response?.status ?? -1) socket=\(socket)")
                    }
                }
            }
            if capturePresent() { return .success("已恢复 Clash TUN") }
            Thread.sleep(forTimeInterval: 0.4)
        }
        if capturePresent() { return .success("已恢复 Clash TUN") }
        return .failure(launcherError("已请求打开 Clash TUN，但 198.18 网卡没有回来", code: 52))
    }

    private static func silence(socket: String, secrets: [String], into result: inout SilenceResult) {
        guard var probe = UnixSocketHTTP.send(socketPath: socket, method: "GET", path: "/version", body: nil, bearer: nil, timeout: 3) else {
            LauncherLog.write("clash socket unreachable \(socket)")
            return
        }
        var bearer: String?
        if probe.status == 401 {
            for secret in secrets {
                guard let authed = UnixSocketHTTP.send(socketPath: socket, method: "GET", path: "/version", body: nil, bearer: secret, timeout: 3),
                      (200..<300).contains(authed.status) else { continue }
                bearer = secret
                probe = authed
                break
            }
        }
        if !(200..<300).contains(probe.status),
           let root = UnixSocketHTTP.send(socketPath: socket, method: "GET", path: "/", body: nil, bearer: bearer, timeout: 3),
           (200..<300).contains(root.status) {
            probe = root
        }
        guard (200..<300).contains(probe.status) else {
            LauncherLog.write("clash version status=\(probe.status) socket=\(socket)")
            return
        }
        result.sawClash = true
        LauncherLog.write("clash controller reachable \(socket)")

        var tunEnabled: Bool?
        if let configs = UnixSocketHTTP.send(socketPath: socket, method: "GET", path: "/configs", body: nil, bearer: bearer, timeout: 3),
           (200..<300).contains(configs.status),
           let runtime = ClashRuntimeParser.parse(configs.body) {
            result.ports.formUnion(runtime.ports)
            tunEnabled = runtime.tunEnabled
        }
        if tunEnabled == false {
            result.notes.append("Clash 内核在运行，TUN 已关闭")
            return
        }

        let body = Data(ClashRuntimeParser.disableTunBody.utf8)
        let patched = UnixSocketHTTP.send(socketPath: socket, method: "PATCH", path: "/configs", body: body, bearer: bearer, timeout: 5)
        if let patched, (200..<300).contains(patched.status) {
            result.notes.append("已关闭 Clash TUN")
            _ = UnixSocketHTTP.send(socketPath: socket, method: "DELETE", path: "/connections", body: nil, bearer: bearer, timeout: 3)
            LauncherLog.write("clash tun disabled \(socket)")
        } else {
            LauncherLog.write("clash tun patch failed status=\(patched?.status ?? -1) socket=\(socket)")
        }
    }

    private static func tunEnabled(on socket: String, secrets: [String]) -> Bool? {
        guard let access = openController(socket: socket, secrets: secrets) else { return nil }
        guard let configs = UnixSocketHTTP.send(socketPath: socket, method: "GET", path: "/configs", body: nil, bearer: access.bearer, timeout: 3),
              (200..<300).contains(configs.status),
              let runtime = ClashRuntimeParser.parse(configs.body) else {
            return false
        }
        return runtime.tunEnabled == true
    }

    private struct ControllerAccess {
        var bearer: String?
    }

    private static func openController(socket: String, secrets: [String]) -> ControllerAccess? {
        guard var probe = UnixSocketHTTP.send(socketPath: socket, method: "GET", path: "/version", body: nil, bearer: nil, timeout: 3) else {
            return nil
        }
        var bearer: String?
        if probe.status == 401 {
            var accepted = false
            for secret in secrets {
                guard let authed = UnixSocketHTTP.send(socketPath: socket, method: "GET", path: "/version", body: nil, bearer: secret, timeout: 3),
                      (200..<300).contains(authed.status) else { continue }
                bearer = secret
                probe = authed
                accepted = true
                break
            }
            if !accepted { return nil }
        }
        if !(200..<300).contains(probe.status) {
            guard let root = UnixSocketHTTP.send(socketPath: socket, method: "GET", path: "/", body: nil, bearer: bearer, timeout: 3),
                  (200..<300).contains(root.status) else { return nil }
        }
        return ControllerAccess(bearer: bearer)
    }

    private static func candidateSockets(extra: [String]) -> [String] {
        var paths = extra
        let ps = Shell.run("/bin/ps", ["-axww", "-o", "command="], timeout: 5)
        paths.append(contentsOf: ClashProcess.controllerSockets(fromPS: ps.output))
        paths.append("/var/run/clash-verge-service/users/\(getuid())/verge-mihomo.sock")
        paths.append("/tmp/verge/verge-mihomo.sock")
        if let tmp = getenv("TMPDIR") {
            paths.append(URL(fileURLWithPath: String(cString: tmp)).appendingPathComponent("verge-mihomo.sock").path)
        }
        return uniqueStrings(paths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter(pathExists)
    }

    private static func configFiles() -> (sockets: [String], secrets: [String]) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let bundles = [
            "io.github.clash-verge-rev.clash-verge-rev",
            "io.github.clash-verge-rev.clash-verge-rev.dev"
        ]
        var sockets: [String] = []
        var secrets: [String] = []
        for bundle in bundles {
            for name in ["clash-verge.yaml", "config.yaml"] {
                let path = "\(home)/Library/Application Support/\(bundle)/\(name)"
                guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
                if let socket = ClashYAML.externalControllerUnix(in: text) { sockets.append(socket) }
                if let secret = ClashYAML.secret(in: text) { secrets.append(secret) }
            }
        }
        LauncherLog.write("clash config sockets=\(sockets.count)")
        return (sockets, uniqueStrings(secrets))
    }
}

enum SystemProxyCleaner {
    static func disableLoopbackClashProxies(ports: Set<Int>) -> Result<String, Error> {
        guard !ports.isEmpty else { return .success("") }
        let list = Shell.run("/usr/sbin/networksetup", ["-listallnetworkservices"], timeout: 8)
        guard list.status == 0 else {
            LauncherLog.write("networksetup list failed status=\(list.status)")
            return .success("")
        }
        var disabled: [String] = []
        var leftover: (service: String, server: String, port: Int)?
        for service in NetworkServiceList.parse(list.output) {
            let kinds: [(get: String, set: String, label: String)] = [
                ("-getwebproxy", "-setwebproxystate", "网页"),
                ("-getsecurewebproxy", "-setsecurewebproxystate", "安全网页"),
                ("-getsocksfirewallproxy", "-setsocksfirewallproxystate", "SOCKS")
            ]
            for kind in kinds {
                let info = Shell.run("/usr/sbin/networksetup", [kind.get, service], timeout: 8)
                guard let setting = SystemProxyParser.parse(info.output),
                      setting.enabled,
                      SystemProxyParser.isLoopback(setting.server),
                      ports.contains(setting.port) else { continue }
                let off = Shell.run("/usr/sbin/networksetup", [kind.set, service, "off"], timeout: 8)
                let again = Shell.run("/usr/sbin/networksetup", [kind.get, service], timeout: 8)
                let stillOn = SystemProxyParser.parse(again.output)?.enabled == true
                if off.status == 0 && !stillOn {
                    disabled.append("\(service) \(kind.label):\(setting.port)")
                    LauncherLog.write("system proxy off service=\(service) kind=\(kind.label) port=\(setting.port)")
                } else if stillOn {
                    leftover = (service, setting.server, setting.port)
                    LauncherLog.write("system proxy remains service=\(service) port=\(setting.port) status=\(off.status)")
                }
            }
        }
        if let leftover {
            return .failure(launcherError(ClashMessages.proxyRemains(server: leftover.server, port: leftover.port, service: leftover.service), code: 33))
        }
        if disabled.isEmpty { return .success("") }
        return .success("已关闭系统代理（\(disabled.joined(separator: "、"))）")
    }
}

enum ClashRestoreStore {
    static func load() -> ClashRestorePlan {
        guard let data = try? Data(contentsOf: fileURL),
              let plan = try? JSONDecoder().decode(ClashRestorePlan.self, from: data) else {
            return .inactive
        }
        return plan.sanitized()
    }

    static func save(_ plan: ClashRestorePlan) {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(plan)
            try data.write(to: fileURL, options: .atomic)
            LauncherLog.write("clash restore saved should=\(plan.shouldRestore) apps=\(plan.apps.count) tun=\(plan.tunWasEnabled) service=\(plan.serviceMode)")
        } catch {
            LauncherLog.write("clash restore save failed")
        }
    }

    static func clear() {
        save(.inactive)
    }

    private static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClaudeLauncher/clash-restore.json")
    }
}

// MARK: - Tailscale command line

enum TailscaleCLI {
    static func resolve() -> String? {
        let candidates = [
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        let which = Shell.run("/usr/bin/which", ["tailscale"], timeout: 3)
        let found = which.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if which.status == 0, found.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: found) {
            return found
        }
        return nil
    }
}

// MARK: - Workflow model

enum StepState {
    case idle
    case running
    case success
    case failure
    case warning

    var logName: String {
        switch self {
        case .idle: return "idle"
        case .running: return "running"
        case .success: return "success"
        case .failure: return "failure"
        case .warning: return "warning"
        }
    }
}

struct WorkflowStep: Identifiable {
    let id: Int
    let title: String
    var detail: String
    var state: StepState
}

final class WorkflowModel: ObservableObject {
    @Published var steps: [WorkflowStep] = WorkflowModel.makeSteps()
    @Published var isRunning = false
    @Published var isShuttingDown = false
    @Published var summary = "点击上方按钮，按顺序准备并启动"
    @Published var ipDisplay = "尚未检测"
    @Published var floatAfterStart = FloatPreference.enabled
    /// Ignore toggle callbacks while the window is being replaced by the mascot.
    var suppressFloatToggle = false

    private let tailscaleName = "Tailscale"
    var requestExpand: (() -> Void)?
    var requestCollapse: (() -> Void)?
    private var collapseOnLaunchSuccess = false

    func runAll() {
        guard !isRunning else { return }
        requestExpand?()
        collapseOnLaunchSuccess = true
        reset()
        isRunning = true
        summary = "正在执行准备流程…"
        LauncherLog.write("workflow start version=\(LauncherVersion.marketing)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performFullWorkflow()
        }
    }

    func launchManually() {
        guard !isRunning else { return }
        requestExpand?()
        collapseOnLaunchSuccess = false
        reset()
        steps[0].detail = "手动启动：跳过此步骤"
        steps[1].detail = "手动启动：跳过此步骤"
        steps[4] = WorkflowStep(id: 4, title: "手动启动 Claude", detail: "等待出口检测结果", state: .idle)
        isRunning = true
        setStep(2, state: .running, detail: "正在检测 Claude 出口…")
        setStep(3, state: .idle, detail: "等待地区判断")
        setStep(4, state: .idle, detail: "等待地区判断")
        updateSummary("手动启动前，正在重新检测出口 IP…")
        LauncherLog.write("manual launch start version=\(LauncherVersion.marketing)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performIPCheckAndLaunch()
        }
    }

    func shutDown() {
        guard !isRunning else { return }
        requestExpand?()
        collapseOnLaunchSuccess = false
        steps = Self.makeShutdownSteps()
        ipDisplay = "本次关闭不检测出口"
        isRunning = true
        isShuttingDown = true
        summary = "正在关闭 Claude 和 Tailscale…"
        LauncherLog.write("shutdown start version=\(LauncherVersion.marketing)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performShutdown()
        }
    }

    func showFullWindow() {
        requestExpand?()
    }

    private static func makeSteps() -> [WorkflowStep] {
        [
            WorkflowStep(id: 0, title: "关闭其他 VPN", detail: "Clash、Shadowrocket 等", state: .idle),
            WorkflowStep(id: 1, title: "启动并连接 Tailscale", detail: "以 Tailscale 后端状态为准", state: .idle),
            WorkflowStep(id: 2, title: "检测出口 IP", detail: "由 App 直接检测", state: .idle),
            WorkflowStep(id: 3, title: "附加检查", detail: "时区、DNS、IPv6，仅提示", state: .idle),
            WorkflowStep(id: 4, title: "自动启动 Claude", detail: "仅支持地区自动启动", state: .idle)
        ]
    }

    private static func makeShutdownSteps() -> [WorkflowStep] {
        [
            WorkflowStep(id: 0, title: "退出 Claude", detail: "仅退出 /Applications/Claude.app", state: .idle),
            WorkflowStep(id: 1, title: "断开 Tailscale", detail: "tailscale down，保留出口节点设置", state: .idle),
            WorkflowStep(id: 2, title: "退出 Tailscale", detail: "后端停止后再退出 App", state: .idle),
            WorkflowStep(id: 3, title: "恢复 Clash", detail: "仅恢复一键启动关掉的 Clash", state: .idle)
        ]
    }

    private func reset() {
        steps = Self.makeSteps()
        ipDisplay = "尚未检测"
    }

    private func performFullWorkflow() {
        setStep(0, state: .running, detail: "正在关闭其他 VPN…")
        switch closeOtherVPNs() {
        case .success(let detail):
            setStep(0, state: .success, detail: detail)
        case .failure(let error):
            setStep(0, state: .failure, detail: error.localizedDescription)
            setStep(1, state: .idle, detail: "上一步失败，未连接")
            setStep(2, state: .idle, detail: "尚未检测")
            setStep(3, state: .idle, detail: "尚未检查")
            setStep(4, state: .idle, detail: "尚未启动")
            finish("关闭其他 VPN 失败，已停止流程")
            return
        }

        setStep(1, state: .running, detail: "正在确认 Tailscale 后端…")
        switch connectTailscale() {
        case .success(let message):
            setStep(1, state: .success, detail: message)
        case .failure(let error):
            setStep(1, state: .failure, detail: error.localizedDescription)
            setStep(2, state: .idle, detail: "Tailscale 连通后再检测")
            setStep(3, state: .idle, detail: "尚未检查")
            setStep(4, state: .idle, detail: "尚未启动")
            finish("Tailscale 没有连上，请看这一步的说明后重试")
            return
        }

        setStep(2, state: .running, detail: "正在检测 Claude 出口…")
        performIPCheckAndLaunch()
    }

    private func performShutdown() {
        var problems: [String] = []

        setStep(0, state: .running, detail: "正在退出 Claude…")
        let claudeQuit: Bool
        switch quitApplication(
            at: "/Applications/Claude.app",
            bundleIDs: ["com.anthropic.claudefordesktop"],
            displayName: "Claude"
        ) {
        case .success(let detail):
            claudeQuit = true
            setStep(0, state: .success, detail: detail)
        case .failure(let error):
            claudeQuit = false
            setStep(0, state: .failure, detail: error.localizedDescription)
            problems.append(error.localizedDescription)
        }

        setStep(1, state: .running, detail: "正在执行 tailscale down…")
        let backend = stopTailscaleBackend()
        switch backend {
        case .success(let detail):
            setStep(1, state: .success, detail: detail)
        case .failure(let error):
            setStep(1, state: .failure, detail: error.localizedDescription)
            problems.append(error.localizedDescription)
        }

        setStep(2, state: .running, detail: "正在退出 Tailscale…")
        let tailscaleDown: Bool
        switch quitTailscaleApp(backendWasDown: {
            if case .success = backend { return true }
            return false
        }()) {
        case .success(let detail):
            tailscaleDown = true
            setStep(2, state: .success, detail: detail)
        case .failure(let error):
            tailscaleDown = false
            setStep(2, state: .failure, detail: error.localizedDescription)
            problems.append(error.localizedDescription)
        }

        let plan = ClashRestoreStore.load()
        LauncherLog.write("clash restore loaded should=\(plan.shouldRestore) apps=\(plan.apps.count) tun=\(plan.tunWasEnabled) service=\(plan.serviceMode)")
        switch ClashRestoreGate.outcome(claudeQuit: claudeQuit, tailscaleDown: tailscaleDown, shouldRestore: plan.shouldRestore) {
        case .skip:
            setStep(3, state: .success, detail: "启动时没有关掉 Clash，所以不会打开它")
        case .blocked(let message):
            setStep(3, state: .failure, detail: message)
            problems.append(message)
        case .restore:
            setStep(3, state: .running, detail: "Tailscale 已断开，正在恢复 Clash…")
            switch restoreClash(plan) {
            case .success(let detail):
                ClashRestoreStore.clear()
                setStep(3, state: .success, detail: detail)
            case .failure(let error):
                setStep(3, state: .failure, detail: error.localizedDescription)
                problems.append(error.localizedDescription)
            }
        }

        if problems.isEmpty {
            if plan.shouldRestore && claudeQuit && tailscaleDown {
                finish("Claude 和 Tailscale 已关闭，Clash 已恢复")
            } else {
                finish("Claude 和 Tailscale 已关闭")
            }
        } else {
            finish("关闭未完成：\(problems.joined(separator: "；"))")
        }
    }

    private func closeOtherVPNs() -> Result<String, Error> {
        let knownBundleIDs: Set<String> = [
            "io.github.clash-verge-rev.clash-verge-rev",
            "io.github.clash-verge-rev.clash-verge-rev.dev",
            "com.follow.clash",
            "com.liguangming.Shadowrocket",
            "com.wwss.WWSS",
            "com.github.yichengchen.clashX",
            "com.nssurge.surge-mac",
            "net.mullvad.vpn",
            "com.expressvpn.ExpressVPN",
            "com.nordvpn.macos"
        ]
        let keywords = ["vpn", "clash", "shadowrocket", "surge", "v2ray", "sing-box", "wireguard", "outline", "flclash", "西部世界"]
        var targeted: [NSRunningApplication] = []
        var clashRecords: [ClashAppRecord] = []

        DispatchQueue.main.sync {
            targeted = NSWorkspace.shared.runningApplications.filter { app in
                let bundleID = (app.bundleIdentifier ?? "").lowercased()
                let name = (app.localizedName ?? "").lowercased()
                if bundleID == "io.tailscale.ipn.macsys" || bundleID == "com.tailscale.ipn.macos" || name == "tailscale" { return false }
                if bundleID == Bundle.main.bundleIdentifier?.lowercased() { return false }
                if knownBundleIDs.contains(where: { $0.lowercased() == bundleID }) { return true }
                return keywords.contains(where: { name.contains($0) || bundleID.contains($0) })
            }
            clashRecords = targeted.compactMap { app in
                guard isClashApp(app) else { return nil }
                let path = app.bundleURL?.path ?? ""
                guard !path.isEmpty else { return nil }
                return ClashAppRecord(path: path, bundleIdentifier: app.bundleIdentifier ?? "")
            }
        }
        let inspection = ClashController.inspect()
        let captureAtStart = ClashController.capturePresent()
        let restorePlan = ClashRestorePlan.decide(
            apps: clashRecords,
            tunWasEnabled: inspection.tunEnabled || captureAtStart,
            serviceMode: inspection.serviceMode
        )
        DispatchQueue.main.sync {
            for app in targeted { _ = app.terminate() }
        }

        Thread.sleep(forTimeInterval: 1.5)
        DispatchQueue.main.sync {
            for app in targeted where !app.isTerminated { _ = app.forceTerminate() }
        }
        Thread.sleep(forTimeInterval: 0.4)
        let stillRunning = targeted.filter { !$0.isTerminated }.compactMap(\.localizedName)
        if !stillRunning.isEmpty {
            LauncherLog.write("vpn apps still running \(stillRunning.joined(separator: ","))")
            ClashRestoreStore.save(.inactive)
            return .failure(launcherError("未能退出：\(stillRunning.joined(separator: "、"))", code: 30))
        }
        ClashRestoreStore.save(restorePlan)

        let sawClashApp = targeted.contains { app in
            let bundleID = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            return bundleID.contains("clash") || name.contains("clash") || name.contains("verge")
        }

        let listResult = Shell.run("/usr/sbin/scutil", ["--nc", "list"])
        guard listResult.status == 0 else {
            return .failure(launcherError("无法读取 VPN 服务列表：\(listResult.output)", code: 31))
        }
        let serviceNames = VPNServiceParser.serviceNames(from: listResult.output, excluding: tailscaleName)
        for service in serviceNames {
            let stopped = Shell.run("/usr/sbin/scutil", ["--nc", "stop", service], timeout: 8)
            guard stopped.status == 0 else {
                return .failure(launcherError("停止 VPN 服务 \(service) 失败：\(stopped.output)", code: 32))
            }
        }

        let captureBefore = captureAtStart
        LauncherLog.write("clash capture before=\(captureBefore) app=\(sawClashApp)")
        let silence = ClashController.silence()
        let involved = silence.sawClash || captureBefore || sawClashApp
        if involved {
            let deadline = Date().addingTimeInterval(6)
            var present = ClashController.capturePresent()
            while present && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.4)
                present = ClashController.capturePresent()
            }
            LauncherLog.write("clash capture after=\(present)")
            if present {
                return .failure(launcherError(ClashMessages.tunRemains, code: 34))
            }
            var ports = silence.ports
            ports.formUnion([7890, 7891, 7892, 7893, 7897, 7898, 7899])
            switch SystemProxyCleaner.disableLoopbackClashProxies(ports: ports) {
            case .failure(let error):
                return .failure(error)
            case .success(let note):
                if !note.isEmpty {
                    var notes = silence.notes
                    notes.append(note)
                    return successDetail(apps: targeted, services: serviceNames, notes: notes)
                }
            }
        }

        return successDetail(apps: targeted, services: serviceNames, notes: silence.notes)
    }

    private func successDetail(apps: [NSRunningApplication], services: [String], notes: [String]) -> Result<String, Error> {
        var pieces: [String] = []
        let appNames = uniqueStrings(apps.compactMap(\.localizedName))
        if !appNames.isEmpty { pieces.append(appNames.joined(separator: "、")) }
        if !services.isEmpty { pieces.append(services.joined(separator: "、")) }
        pieces.append(contentsOf: notes)
        if pieces.isEmpty { return .success("未发现正在运行的其他 VPN") }
        return .success("已处理：\(pieces.joined(separator: "；"))")
    }

    private func connectTailscale() -> Result<String, Error> {
        // Readiness comes from `tailscale status --json`, not `scutil --nc status`.
        // On Demand can mark the system VPN connected while BackendState is Stopped.
        let appPath = "/Applications/Tailscale.app"
        guard FileManager.default.fileExists(atPath: appPath) else {
            return .failure(launcherError(TailscaleMessages.appMissing, code: 10))
        }
        guard let cli = TailscaleCLI.resolve() else {
            return .failure(launcherError(TailscaleMessages.cliMissing, code: 13))
        }
        LauncherLog.write("tailscale cli=\(cli)")

        if !tailscaleAppIsRunning() {
            LauncherLog.write("opening Tailscale.app")
            let opened = Shell.run("/usr/bin/open", [appPath], timeout: 8)
            guard opened.status == 0 else {
                return .failure(launcherError("打开 Tailscale 失败：\(opened.output.trimmingCharacters(in: .whitespacesAndNewlines))", code: 11))
            }
        } else {
            LauncherLog.write("Tailscale.app already running")
        }

        let prefsResult = Shell.run(cli, ["debug", "prefs"], timeout: 8)
        let prefs = TailscalePrefsParser.parse(prefsResult.output)
        LauncherLog.write("prefs wantRunning=\(String(describing: prefs?.wantRunning)) loggedOut=\(String(describing: prefs?.loggedOut)) hasExitNode=\(prefs?.hasExitNode == true)")

        let started = Date()
        let deadline = started.addingTimeInterval(30)
        var upAttempts = 0
        var upError: String?
        var upFinishedAt: Date?
        var last: TailscaleStatus?
        var sawStatus = false

        while Date() < deadline {
            let statusResult = Shell.run(cli, ["status", "--json"], timeout: 8)
            if let status = TailscaleStatusParser.parse(statusResult.output) {
                sawStatus = true
                last = status
                LauncherLog.write("backend=\(status.backendState) selfOnline=\(status.selfOnline) exitSet=\(status.exitNode != nil) exitOnline=\(String(describing: status.exitNode?.online))")
                if status.isReady {
                    return .success(TailscaleMessages.success(status))
                }
                if status.blocker == .notLoggedIn || (prefs?.loggedOut == true && status.backendState.lowercased() != "running") {
                    return .failure(launcherError(TailscaleMessages.failure(blocker: .notLoggedIn, hasSavedExitNode: prefs?.hasExitNode == true), code: 14))
                }
                if status.blocker == .needsMachineAuth {
                    return .failure(launcherError(TailscaleMessages.failure(blocker: .needsMachineAuth, hasSavedExitNode: false), code: 15))
                }
                if status.blocker == .noExitNode {
                    let anchor = upFinishedAt ?? started
                    if Date().timeIntervalSince(anchor) > 5 {
                        return .failure(launcherError(TailscaleMessages.failure(blocker: .noExitNode, hasSavedExitNode: prefs?.hasExitNode == true), code: 16))
                    }
                }
                let loggedOut = prefs?.loggedOut == true || status.loggedOut == true
                if status.shouldBringUp && !loggedOut && upAttempts < 2 {
                    upAttempts += 1
                    LauncherLog.write("bringing tailscale up attempt=\(upAttempts)")
                    upError = bringTailscaleUp(cli)
                    upFinishedAt = Date()
                }
            } else {
                let snippet = statusResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
                LauncherLog.write("tailscale status unavailable code=\(statusResult.status) output=\(String(snippet.prefix(200)))")
            }
            Thread.sleep(forTimeInterval: 0.8)
        }

        if let last, let blocker = last.blocker {
            var message = TailscaleMessages.failure(blocker: blocker, hasSavedExitNode: prefs?.hasExitNode == true)
            if let upError, blocker == .backendStopped || blocker == .starting {
                message += " \(upError)"
            }
            return .failure(launcherError(message, code: 12))
        }
        if !sawStatus {
            var message = TailscaleMessages.serviceUnreachable
            if let upError { message += " \(upError)" }
            return .failure(launcherError(message, code: 17))
        }
        return .failure(launcherError(TailscaleMessages.failure(blocker: .backendStopped, hasSavedExitNode: prefs?.hasExitNode == true), code: 12))
    }

    private func bringTailscaleUp(_ cli: String) -> String? {
        let first = Shell.run(cli, ["up"], timeout: 18)
        LauncherLog.write("tailscale up status=\(first.status) output=\(String(first.output.prefix(400)))")
        if first.status == 0 { return nil }
        if let arguments = TailscaleUpSuggestion.arguments(from: first.output) {
            LauncherLog.write("tailscale up retry argc=\(arguments.count)")
            let second = Shell.run(cli, ["up"] + arguments, timeout: 18)
            LauncherLog.write("tailscale up retry status=\(second.status) output=\(String(second.output.prefix(400)))")
            if second.status == 0 { return nil }
            return TailscaleMessages.upFailed(second.output)
        }
        return TailscaleMessages.upFailed(first.output)
    }

    private func tailscaleAppIsRunning() -> Bool {
        var running = false
        DispatchQueue.main.sync {
            running = NSWorkspace.shared.runningApplications.contains { app in
                let identifier = app.bundleIdentifier ?? ""
                return identifier == "io.tailscale.ipn.macsys" || identifier == "com.tailscale.ipn.macos"
            }
        }
        return running
    }

    private func performIPCheckAndLaunch() {
        switch IPDetector.detect() {
        case .failure(let error):
            setStep(2, state: .failure, detail: error.localizedDescription)
            setStep(3, state: .idle, detail: "尚未检查")
            setStep(4, state: .idle, detail: "未启动")
            finish("IP 检测失败，Claude App 没有启动")
        case .success(let result):
            let ipVersion = result.trace.ip.contains(":") ? "IPv6" : "IPv4"
            let display = "\(result.trace.ip)  ·  \(result.locationDisplay)  ·  \(ipVersion)"
            DispatchQueue.main.async { [weak self] in self?.ipDisplay = display }
            LauncherLog.write("egress ip=\(result.trace.ip) loc=\(result.trace.countryCode) allowed=\(result.trace.isSupportedRegion)")
            if result.trace.isSupportedRegion {
                setStep(2, state: .success, detail: "支持地区：\(result.locationDisplay)（\(result.trace.countryCode)）")
                let warnings = collectExtraWarnings(trace: result.trace, countryName: result.locationDisplay)
                if warnings.isEmpty {
                    setStep(3, state: .success, detail: "时区、DNS 和 IPv6 未发现明显问题")
                } else {
                    setStep(3, state: .warning, detail: warnings.joined(separator: "；") + "。仅提示，不阻止启动")
                }
                setStep(4, state: .running, detail: "正在打开 Claude App…")
                switch launchClaudeApp() {
                case .success(let appPath):
                    setStep(4, state: .success, detail: "已启动：\(appPath)")
                    if warnings.isEmpty {
                        finish("出口位于支持地区，Claude App 已启动", collapseIfLaunch: true)
                    } else {
                        finish("出口位于支持地区，Claude App 已启动。另有 \(warnings.count) 条环境提示", collapseIfLaunch: true)
                    }
                case .failure(let error):
                    setStep(4, state: .failure, detail: error.localizedDescription)
                    finish("地区检测通过，但 Claude App 启动失败")
                }
            } else {
                setStep(2, state: .failure, detail: "当前为 \(result.locationDisplay)（\(result.trace.countryCode)），未列入支持地区")
                setStep(3, state: .idle, detail: "地区未通过，跳过")
                setStep(4, state: .idle, detail: "地区未通过：未启动")
                finish("当前出口未列入 Claude 支持地区，未启动")
            }
        }
    }

    private func collectExtraWarnings(trace: TraceResult, countryName: String) -> [String] {
        let zone = TimeZone.current
        let dns = Shell.run("/usr/sbin/scutil", ["--dns"], timeout: 6)
        let ipv6 = probeIPv6Country()
        let warnings = ExtraCheckReport.warnings(
            trace: trace,
            countryName: countryName,
            now: Date(),
            timeZoneID: zone.identifier,
            gmtOffsetMinutes: zone.secondsFromGMT() / 60,
            dnsOutput: dns.output,
            ipv6Country: ipv6
        )
        LauncherLog.write("extra warnings=\(warnings.count) tz=\(zone.identifier) offsetMin=\(zone.secondsFromGMT() / 60) ipv6=\(ipv6 ?? "none")")
        return warnings
    }

    private func probeIPv6Country() -> String? {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/curl") else { return nil }
        let result = Shell.run("/usr/bin/curl", [
            "-6", "-sS", "--max-time", "8", "--noproxy", "*",
            "-H", "Cache-Control: no-cache",
            "-A", LauncherVersion.userAgent,
            "https://claude.ai/cdn-cgi/trace"
        ], timeout: 12)
        guard result.status == 0, let trace = TraceParser.parse(result.output) else {
            LauncherLog.write("ipv6 probe none status=\(result.status)")
            return nil
        }
        return trace.countryCode
    }

    private func launchClaudeApp() -> Result<String, Error> {
        let appPath = "/Applications/Claude.app"
        guard FileManager.default.fileExists(atPath: appPath) else {
            return .failure(NSError(domain: "ClaudePrep", code: 20, userInfo: [NSLocalizedDescriptionKey: "没有找到 /Applications/Claude.app，请先确认 Claude App 已安装"]))
        }
        let opened = Shell.run("/usr/bin/open", [appPath], timeout: 8)
        guard opened.status == 0 else {
            let message = opened.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(NSError(domain: "ClaudePrep", code: 21, userInfo: [NSLocalizedDescriptionKey: message.isEmpty ? "Claude App 没有成功打开" : message]))
        }
        return .success(appPath)
    }

    private func setStep(_ index: Int, state: StepState, detail: String) {
        LauncherLog.write("step=\(index) state=\(state.logName) \(detail)")
        DispatchQueue.main.async { [weak self] in
            guard let self, self.steps.indices.contains(index) else { return }
            self.steps[index].state = state
            self.steps[index].detail = detail
        }
    }

    private func updateSummary(_ value: String) {
        DispatchQueue.main.async { [weak self] in self?.summary = value }
    }

    private func finish(_ value: String, collapseIfLaunch: Bool = false) {
        let collapse = collapseOnLaunchSuccess && collapseIfLaunch
        collapseOnLaunchSuccess = false
        LauncherLog.write("finish \(value) mini=\(collapse)")
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                LauncherLog.write("mini: finish block dropped, model gone")
                return
            }
            self.summary = value
            self.isRunning = false
            self.isShuttingDown = false
            guard collapse else { return }
            LauncherLog.write("mini: finish scheduled collapse hasCallback=\(self.requestCollapse != nil) enabled=\(FloatPreference.enabled)")
            guard FloatPreference.enabled else {
                LauncherLog.write("mini: floating disabled, staying on full window")
                return
            }
            // Let the SwiftUI update land first. Updating the hosting view in the
            // same turn as orderOut puts the main window back on screen.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.requestCollapse?()
                if self.requestCollapse == nil {
                    LauncherLog.write("mini: collapse callback missing")
                }
            }
        }
    }

    private func restoreClash(_ plan: ClashRestorePlan) -> Result<String, Error> {
        var notes: [String] = []
        var problems: [String] = []
        if !plan.apps.isEmpty {
            switch reopenClashApps(plan.apps) {
            case .success(let note):
                notes.append(note)
            case .failure(let error):
                problems.append(error.localizedDescription)
            }
        }
        if plan.tunWasEnabled {
            switch ClashController.enableTun() {
            case .success(let note):
                notes.append(note)
            case .failure(let error):
                problems.append(error.localizedDescription)
            }
        }
        if problems.isEmpty {
            let detail = notes.isEmpty ? "已恢复 Clash" : notes.joined(separator: "；")
            return .success(detail)
        }
        return .failure(launcherError("恢复 Clash 失败：\(problems.joined(separator: "；"))", code: 53))
    }

    private func reopenClashApps(_ apps: [ClashAppRecord]) -> Result<String, Error> {
        let launchable = ClashRestorePlan.launchableApps(apps)
        guard !launchable.isEmpty else {
            return .failure(launcherError("没能重新打开 Clash：找不到原来的应用", code: 54))
        }
        for app in launchable where !FileManager.default.fileExists(atPath: app.path) {
            LauncherLog.write("clash app path missing")
            return .failure(launcherError("没能重新打开 Clash：找不到原来的应用", code: 54))
        }
        for app in launchable {
            let status = Shell.launch("/usr/bin/open", [app.path], timeout: 5)
            LauncherLog.write("clash open status=\(status) app=\(URL(fileURLWithPath: app.path).lastPathComponent)")
        }
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if ClashLaunchCheck.isVisible(clashSnapshots(), expected: launchable) {
                LauncherLog.write("clash app visible")
                return .success(planTunNote(apps: launchable))
            }
            Thread.sleep(forTimeInterval: 0.4)
        }
        return .failure(launcherError("没能重新打开 Clash", code: 55))
    }

    private func clashSnapshots() -> [ClashProcessSnapshot] {
        var snapshots: [ClashProcessSnapshot] = []
        DispatchQueue.main.sync {
            snapshots = NSWorkspace.shared.runningApplications.map { app in
                ClashProcessSnapshot(
                    path: app.bundleURL?.path ?? "",
                    bundleIdentifier: app.bundleIdentifier ?? "",
                    name: app.localizedName ?? ""
                )
            }
        }
        return snapshots
    }

    private func planTunNote(apps: [ClashAppRecord]) -> String {
        let name = apps.first.flatMap { URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent } ?? "Clash"
        return "已重新打开 \(name)"
    }

    private func isClashApp(_ app: NSRunningApplication) -> Bool {
        let bundleID = (app.bundleIdentifier ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()
        return bundleID.contains("clash") || bundleID.contains("verge") || name.contains("clash") || name.contains("verge")
    }

    private func quitApplication(at bundlePath: String, bundleIDs: Set<String>, displayName: String) -> Result<String, Error> {
        var matches: [NSRunningApplication] = []
        DispatchQueue.main.sync {
            matches = NSWorkspace.shared.runningApplications.filter { app in
                if let identifier = app.bundleIdentifier, bundleIDs.contains(identifier) { return true }
                let path = app.bundleURL?.path ?? ""
                return path == bundlePath || path.hasPrefix(bundlePath + "/")
            }
            for app in matches { _ = app.terminate() }
        }
        if matches.isEmpty {
            LauncherLog.write("quit \(displayName) not running")
            return .success("\(displayName) 未在运行")
        }
        Thread.sleep(forTimeInterval: 1.2)
        DispatchQueue.main.sync {
            for app in matches where !app.isTerminated { _ = app.forceTerminate() }
        }
        Thread.sleep(forTimeInterval: 0.4)
        let still = matches.filter { !$0.isTerminated }.compactMap(\.localizedName)
        if !still.isEmpty {
            LauncherLog.write("quit \(displayName) still running")
            return .failure(launcherError("未能退出 \(displayName)", code: 45))
        }
        LauncherLog.write("quit \(displayName) ok")
        return .success("已退出 \(displayName)")
    }

    private func stopTailscaleBackend() -> Result<String, Error> {
        guard let cli = TailscaleCLI.resolve() else {
            return .failure(launcherError(TailscaleMessages.cliMissing, code: 40))
        }
        LauncherLog.write("tailscale down cli=\(cli)")
        let down = Shell.run(cli, TailscaleShutdown.downArguments, timeout: 20)
        LauncherLog.write("tailscale down status=\(down.status) output=\(String(down.output.prefix(400)))")

        let deadline = Date().addingTimeInterval(15)
        var last: TailscaleStatus?
        while Date() < deadline {
            let statusResult = Shell.run(cli, ["status", "--json"], timeout: 8)
            if let status = TailscaleStatusParser.parse(statusResult.output) {
                last = status
                LauncherLog.write("shutdown backend=\(status.backendState) wantRunning=\(String(describing: status.wantRunning))")
                if TailscaleShutdown.isDown(status) {
                    let prefsResult = Shell.run(cli, ["debug", "prefs"], timeout: 8)
                    let prefs = TailscalePrefsParser.parse(prefsResult.output)
                    LauncherLog.write("shutdown prefs wantRunning=\(String(describing: prefs?.wantRunning)) hasExitNode=\(prefs?.hasExitNode == true)")
                    if prefs?.wantRunning == true {
                        return .failure(launcherError("tailscale down 之后后端仍要求保持运行", code: 41))
                    }
                    let kept = prefs?.hasExitNode == true ? "原来的出口节点设置已保留" : "后端已停止"
                    return .success("后端已停止（\(status.backendState)）。\(kept)")
                }
            } else {
                let snippet = statusResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
                LauncherLog.write("shutdown status unavailable code=\(statusResult.status) output=\(String(snippet.prefix(200)))")
            }
            Thread.sleep(forTimeInterval: 0.6)
        }
        if let last {
            return .failure(launcherError("Tailscale 后端仍是 \(last.backendState)，出口还可能在转发流量", code: 42))
        }
        if down.status != 0 {
            return .failure(launcherError(TailscaleMessages.downFailed(down.output), code: 43))
        }
        return .failure(launcherError("无法确认 Tailscale 后端已停止", code: 44))
    }

    private func quitTailscaleApp(backendWasDown: Bool) -> Result<String, Error> {
        let quit = quitApplication(
            at: "/Applications/Tailscale.app",
            bundleIDs: ["io.tailscale.ipn.macsys", "com.tailscale.ipn.macos"],
            displayName: "Tailscale"
        )
        if case .failure(let error) = quit {
            return .failure(error)
        }
        guard let cli = TailscaleCLI.resolve() else {
            if backendWasDown {
                return .success("\(quitMessage(quit))。关闭前后端已停止")
            }
            return .failure(launcherError("已退出 Tailscale，但找不到命令行，无法确认后端已停止", code: 46))
        }
        var last: TailscaleStatus?
        for _ in 0..<4 {
            let statusResult = Shell.run(cli, ["status", "--json"], timeout: 5)
            if let status = TailscaleStatusParser.parse(statusResult.output) {
                last = status
                LauncherLog.write("shutdown after quit backend=\(status.backendState)")
            }
            Thread.sleep(forTimeInterval: 0.4)
        }
        let quitDetail = quitMessage(quit)
        if let last {
            if TailscaleShutdown.isDown(last) {
                return .success("\(quitDetail)。系统 VPN 开关若仍显示已连接，那是按需连接留下的状态，流量已不再走出口节点")
            }
            return .failure(launcherError("退出 Tailscale 后后端仍是 \(last.backendState)，出口还可能在转发流量", code: 47))
        }
        if backendWasDown {
            return .success("\(quitDetail)。退出后已读不到 Tailscale 状态，关闭前后端已停止。系统 VPN 开关若仍显示已连接，流量已不再走出口节点")
        }
        return .failure(launcherError("退出 Tailscale 后无法确认后端已停止", code: 48))
    }

    private func quitMessage(_ result: Result<String, Error>) -> String {
        if case .success(let detail) = result { return detail }
        return "已退出 Tailscale"
    }
}

private func launcherError(_ message: String, code: Int) -> NSError {
    NSError(domain: "ClaudeLauncher", code: code, userInfo: [NSLocalizedDescriptionKey: message])
}

private func uniqueStrings(_ values: [String]) -> [String] {
    var seen: Set<String> = []
    var result: [String] = []
    for value in values where !value.isEmpty && seen.insert(value).inserted {
        result.append(value)
    }
    return result
}

// MARK: - SwiftUI view

private struct ActionButtonLabel: View {
    var title: String
    var symbol: String?
    var spinning: Bool
    var spinningTint: Color

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                ZStack {
                    if spinning {
                        ProgressView().controlSize(.small).tint(spinningTint)
                    } else if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 11, weight: .semibold))
                    }
                }
                .frame(width: 12, height: 12)
                Text(title).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct RectButtonStyle: ButtonStyle {
    enum Role {
        case launch
        case shutdown
    }

    var role: Role
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .frame(height: compact ? 28 : 34)
            .background(shape.fill(fill(pressed: configuration.isPressed)))
            .overlay(shape.strokeBorder(border, lineWidth: role == .shutdown ? 1 : 0))
            .opacity(isEnabled ? 1 : 0.42)
    }

    private var foreground: Color {
        switch role {
        case .launch:
            return .white
        case .shutdown:
            return Color(red: 0.62, green: 0.22, blue: 0.20)
        }
    }

    private func fill(pressed: Bool) -> Color {
        switch role {
        case .launch:
            return pressed
                ? Color(red: 0.08, green: 0.40, blue: 0.43)
                : Color(red: 0.14, green: 0.46, blue: 0.49)
        case .shutdown:
            return Color(red: 0.62, green: 0.22, blue: 0.20).opacity(pressed ? 0.16 : 0.08)
        }
    }

    private var border: Color {
        Color(red: 0.62, green: 0.22, blue: 0.20).opacity(0.38)
    }
}

private struct StepRow: View {
    let step: WorkflowStep

    private var color: Color {
        switch step.state {
        case .idle: return Color.secondary.opacity(0.55)
        case .running: return .orange
        case .success: return .green
        case .failure: return .red
        case .warning: return Color(red: 0.85, green: 0.55, blue: 0.05)
        }
    }

    private var symbol: String {
        switch step.state {
        case .idle: return "\(step.id + 1)"
        case .running: return "…"
        case .success: return "✓"
        case .failure: return "!"
        case .warning: return "△"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(color.opacity(0.15))
                Circle().stroke(color, lineWidth: 1.5)
                Text(symbol)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(color)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 3) {
                Text(step.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(step.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(detailColor)
                    .lineLimit(4)
            }
            Spacer(minLength: 0)
            if step.state == .running {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, 7)
    }

    private var detailColor: Color {
        switch step.state {
        case .failure: return .red
        case .warning: return Color(red: 0.72, green: 0.42, blue: 0.05)
        default: return .secondary
        }
    }
}

private enum HeaderMark {
    static let image: NSImage = {
        guard let url = Bundle.main.url(forResource: "FloatIcon", withExtension: "png"),
              let image = NSImage(contentsOf: url) else {
            return NSImage()
        }
        image.isTemplate = false
        return image
    }()
}

struct ContentView: View {
    @ObservedObject var model: WorkflowModel

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: HeaderMark.image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Claude 启动助手")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                    Text("VPN → 支持地区 → 自动启动")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 15)
            .padding(.bottom, 13)
            .background(
                LinearGradient(colors: [Color(red: 0.08, green: 0.12, blue: 0.22), Color(red: 0.05, green: 0.32, blue: 0.38)], startPoint: .topLeading, endPoint: .bottomTrailing)
            )

            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    Button(action: model.runAll) {
                        ActionButtonLabel(
                            title: model.isRunning && !model.isShuttingDown ? "正在执行…" : "一键启动",
                            symbol: model.isRunning && !model.isShuttingDown ? nil : "play.fill",
                            spinning: model.isRunning && !model.isShuttingDown,
                            spinningTint: .white
                        )
                    }
                    .buttonStyle(RectButtonStyle(role: .launch))
                    .disabled(model.isRunning)

                    Button(action: model.shutDown) {
                        ActionButtonLabel(
                            title: model.isShuttingDown ? "正在关闭…" : "一键关闭",
                            symbol: model.isShuttingDown ? nil : "stop.fill",
                            spinning: model.isShuttingDown,
                            spinningTint: Color(red: 0.62, green: 0.22, blue: 0.20)
                        )
                    }
                    .buttonStyle(RectButtonStyle(role: .shutdown))
                    .disabled(model.isRunning)
                    .help("退出 Claude 和 Tailscale。如果一键启动关掉过 Clash，会在 Tailscale 确认断开后把它恢复到原来的状态")
                }
                .padding(.top, 16)
                .padding(.bottom, 12)

                Toggle(isOn: $model.floatAfterStart) {
                    Text("启动成功后缩小为悬浮图标")
                        .font(.system(size: 12))
                }
                .toggleStyle(.switch)
                .onChange(of: model.floatAfterStart) { enabled in
                    if model.suppressFloatToggle {
                        if enabled != FloatPreference.enabled {
                            model.floatAfterStart = FloatPreference.enabled
                        }
                        return
                    }
                    let turnedOff = FloatPreference.enabled && !enabled
                    FloatPreference.enabled = enabled
                    if turnedOff { model.showFullWindow() }
                }
                .padding(.bottom, 8)

                ForEach(model.steps) { step in
                    StepRow(step: step)
                    if step.id != model.steps.last?.id { Divider().opacity(0.55) }
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("当前 Claude 出口")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(model.ipDisplay)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                .padding(.top, 11)

                Text(model.summary)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 11)

                Button("手动启动 Claude", action: model.launchManually)
                    .buttonStyle(.bordered)
                    .disabled(model.isRunning)
                    .padding(.top, 12)

                HStack(spacing: 5) {
                    Image(systemName: "lock.shield")
                    Text("手动启动也会先检测 IP；失败则停止")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .padding(.top, 10)

                Text(LauncherLog.displayPath)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .trailing, spacing: 1) {
                    Text("版本 \(appVersion)")
                    Text("作者：RoyLau")
                    Text("llzzyyssyy@gmail.com")
                }
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 4)
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 15)
            .background(.ultraThickMaterial)
        }
        .frame(width: 372)
        .fixedSize(horizontal: true, vertical: true)
        .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 24, x: 0, y: 10)
    }
}

private enum FloatPreference {
    static let key = "claudeLauncher.floatAfterStart"

    static var enabled: Bool {
        get {
            guard UserDefaults.standard.object(forKey: key) != nil else { return true }
            return UserDefaults.standard.bool(forKey: key)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }
}

// MARK: - Floating mini icon

private final class MiniFloatRootView: NSView {
    let model: WorkflowModel
    var onExpand: () -> Void = {}
    var onHoverChanged: (Bool) -> Void = { _ in }
    var onDragBegan: () -> NSPoint = { .zero }
    var onDragMoved: (CGSize, NSPoint) -> Void = { _, _ in }
    var onDragEnded: () -> Void = {}
    var showsButtons = false

    private let icon = NSImageView()
    private let launch = IconLabelButton()
    private let shutdown = IconLabelButton()
    private var tracking: NSTrackingArea?
    private var downScreen: NSPoint?
    private var dragOrigin: NSPoint?
    private var dragging = false

    init(model: WorkflowModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 96, height: 96))
        wantsLayer = true
        if let url = Bundle.main.url(forResource: "FloatIcon", withExtension: "png") {
            icon.image = NSImage(contentsOf: url)
        }
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.toolTip = "双击回到完整窗口"
        addSubview(icon)
        launch.apply(title: "一键启动", symbol: "play.fill", launchStyle: true)
        shutdown.apply(title: "一键关闭", symbol: "stop.fill", launchStyle: false)
        shutdown.toolTip = "退出 Claude 和 Tailscale。如果一键启动关掉过 Clash，会在 Tailscale 确认断开后把它恢复到原来的状态"
        launch.onClick = { [weak self] in self?.model.runAll() }
        shutdown.onClick = { [weak self] in self?.model.shutDown() }
        launch.onHover = { [weak self] inside in self?.noteButtonHover(inside) }
        shutdown.onHover = { [weak self] inside in self?.noteButtonHover(inside) }
        addSubview(launch)
        addSubview(shutdown)
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        if !dragging { onHoverChanged(true) }
    }

    override func mouseExited(with event: NSEvent) {
        if dragging || pointerStillInside() { return }
        onHoverChanged(false)
    }

    private func noteButtonHover(_ inside: Bool) {
        if dragging { return }
        if inside || pointerStillInside() {
            onHoverChanged(true)
        } else {
            onHoverChanged(false)
        }
    }

    private func pointerStillInside() -> Bool {
        guard let window else { return false }
        return bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard icon.frame.contains(point) else { return }
        downScreen = NSEvent.mouseLocation
        dragging = false
        dragOrigin = nil
        if event.clickCount == 2 { onExpand() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let downScreen else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - downScreen.x
        let dy = now.y - downScreen.y
        if !dragging && hypot(dx, dy) < 6 { return }
        if !dragging {
            dragging = true
            setIdlePaused(true)
            onHoverChanged(false)
            dragOrigin = onDragBegan()
        }
        if let dragOrigin {
            onDragMoved(CGSize(width: dx, height: -dy), dragOrigin)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = dragging
        if dragging { onDragEnded() }
        dragging = false
        downScreen = nil
        dragOrigin = nil
        if wasDragging { setIdlePaused(false) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installIdleAnimation()
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 9
        let iconSide: CGFloat = 78
        let buttonHeight: CGFloat = 30
        let gap: CGFloat = 6
        launch.isHidden = !showsButtons
        shutdown.isHidden = !showsButtons
        let iconX = (bounds.width - iconSide) / 2
        let iconFrame: NSRect
        if showsButtons {
            let iconY = bounds.height - pad - iconSide
            iconFrame = NSRect(x: iconX, y: iconY, width: iconSide, height: iconSide)
            let buttonWidth = bounds.width - pad * 2
            let launchY = iconY - gap - buttonHeight
            launch.frame = NSRect(x: pad, y: launchY, width: buttonWidth, height: buttonHeight)
            shutdown.frame = NSRect(x: pad, y: launchY - gap - buttonHeight, width: buttonWidth, height: buttonHeight)
        } else {
            iconFrame = NSRect(x: iconX, y: (bounds.height - iconSide) / 2, width: iconSide, height: iconSide)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        icon.frame = iconFrame
        CATransaction.commit()
        launch.isEnabledButton = !model.isRunning
        shutdown.isEnabledButton = !model.isRunning
        installIdleAnimation()
    }

    private func installIdleAnimation() {
        icon.wantsLayer = true
        guard let layer = icon.layer, layer.animation(forKey: "mascot-bob") == nil else { return }
        let bob = CABasicAnimation(keyPath: "transform.translation.y")
        bob.fromValue = -3
        bob.toValue = 3
        bob.duration = 2.7
        bob.autoreverses = true
        bob.repeatCount = .infinity
        bob.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        bob.isRemovedOnCompletion = false

        let tilt = CAKeyframeAnimation(keyPath: "transform.rotation.z")
        let degree = CGFloat.pi / 180
        tilt.values = [0, 0, 3.5 * degree, -2.5 * degree, 1.5 * degree, 0, 0].map { NSNumber(value: Double($0)) }
        tilt.keyTimes = [0, 0.42, 0.52, 0.64, 0.74, 0.86, 1].map { NSNumber(value: $0) }
        tilt.duration = 8.6
        tilt.repeatCount = .infinity
        tilt.calculationMode = .cubic
        tilt.isRemovedOnCompletion = false

        let breath = CABasicAnimation(keyPath: "transform.scale")
        breath.fromValue = 1
        breath.toValue = 1.03
        breath.duration = 3.4
        breath.autoreverses = true
        breath.repeatCount = .infinity
        breath.timeOffset = 1.15
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breath.isRemovedOnCompletion = false

        layer.add(bob, forKey: "mascot-bob")
        layer.add(tilt, forKey: "mascot-tilt")
        layer.add(breath, forKey: "mascot-breath")
    }

    private func setIdlePaused(_ paused: Bool) {
        guard let layer = icon.layer else { return }
        if paused {
            let pausedAt = layer.convertTime(CACurrentMediaTime(), from: nil)
            layer.speed = 0
            layer.timeOffset = pausedAt
            return
        }
        let pausedAt = layer.timeOffset
        layer.speed = 1
        layer.timeOffset = 0
        layer.beginTime = 0
        layer.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - pausedAt
    }

}

private final class IconLabelButton: NSView {
    var onClick: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }
    var isEnabledButton = true { didSet { refreshAppearance() } }
    private var title = ""
    private var symbol = "play.fill"
    private var launchStyle = true
    private var pressed = false
    private var hovered = false
    private var tracking: NSTrackingArea?

    func apply(title: String, symbol: String, launchStyle: Bool) {
        self.title = title
        self.symbol = symbol
        self.launchStyle = launchStyle
        wantsLayer = true
        layer?.cornerRadius = 8
        refreshAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        refreshAppearance()
        onHover(true)
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        pressed = false
        refreshAppearance()
        onHover(false)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabledButton else { return }
        pressed = true
        refreshAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside && isEnabledButton
        pressed = false
        hovered = inside
        refreshAppearance()
        if fire { onClick() }
    }

    private func refreshAppearance() {
        wantsLayer = true
        let scale: CGFloat = pressed ? 0.96 : (hovered && isEnabledButton ? 1.06 : 1)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        layer?.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        let palette = colors()
        palette.fill.setFill()
        shape.fill()
        if !hovered && !pressed {
            NSColor.black.withAlphaComponent(0.10).setStroke()
            shape.lineWidth = 1
            shape.stroke()
        }
        let glyph: CGFloat = 12
        let gap: CGFloat = 6
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: palette.ink]
        let textSize = (title as NSString).size(withAttributes: attributes)
        let groupWidth = glyph + gap + textSize.width
        let originX = max(8, (bounds.width - groupWidth) / 2)
        let glyphRect = NSRect(x: originX, y: (bounds.height - glyph) / 2, width: glyph, height: glyph)
        if let image = Self.tintedSymbol(symbol, tint: palette.ink) {
            image.draw(in: glyphRect, from: .zero, operation: .sourceOver, fraction: 1)
        }
        let textY = (bounds.height - textSize.height) / 2
        (title as NSString).draw(at: NSPoint(x: originX + glyph + gap, y: textY), withAttributes: attributes)
    }

    private func colors() -> (fill: NSColor, ink: NSColor) {
        let teal = NSColor(calibratedRed: 0.14, green: 0.46, blue: 0.49, alpha: 1)
        let brightRed = NSColor(calibratedRed: 0.95, green: 0.18, blue: 0.16, alpha: 1)
        let accent = launchStyle ? teal : brightRed
        if !isEnabledButton {
            return (NSColor(calibratedWhite: 0.98, alpha: 0.55), accent.withAlphaComponent(0.45))
        }
        if pressed {
            let deeper = launchStyle
                ? NSColor(calibratedRed: 0.08, green: 0.34, blue: 0.37, alpha: 1)
                : NSColor(calibratedRed: 0.72, green: 0.08, blue: 0.07, alpha: 1)
            return (deeper, .white)
        }
        if hovered {
            return (accent, .white)
        }
        return (NSColor(calibratedWhite: 0.98, alpha: 0.96), accent)
    }

    /// Palette colors bake the ink in. sourceAtop then replaces any leftover
    /// template black while keeping the symbol's alpha, so the glyph matches
    /// the title instead of staying black.
    private static func tintedSymbol(_ name: String, tint: NSColor) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else {
            return nil
        }
        let side: CGFloat = 12
        let canvas = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            tint.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        canvas.isTemplate = false
        return canvas
    }
}

private final class MiniFloatController {
    private let model: WorkflowModel
    private var panel: NSPanel?
    private var root: MiniFloatRootView?
    private let collapsed = NSSize(width: 96, height: 96)
    private let expanded = NSSize(width: 148, height: 168)
    private var dragging = false
    private var iconOrigin = NSPoint.zero

    init(model: WorkflowModel) {
        self.model = model
    }

    func show() {
        let panel = ensurePanel()
        let screens = NSScreen.screens.map(\.visibleFrame)
        let preferred = NSScreen.main?.visibleFrame ?? screens.first ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let saved = savedOrigin()
        iconOrigin = MiniFrame.resolvedOrigin(
            saved: saved.map { CGPoint(x: $0.x, y: $0.y) },
            width: collapsed.width,
            height: collapsed.height,
            preferred: preferred,
            screens: screens.isEmpty ? [preferred] : screens
        )
        if let saved, iconOrigin.x != saved.x || iconOrigin.y != saved.y {
            LauncherLog.write("mini: saved position off-screen (\(saved.x),\(saved.y)), reset")
            saveOrigin()
        } else if saved == nil {
            LauncherLog.write("mini: no saved position, using main screen")
        }
        setHover(false)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        LauncherLog.write("mini: panel ordered front frame=\(Self.rectText(panel.frame)) visible=\(panel.isVisible) onScreen=\(panel.screen != nil) level=\(panel.level.rawValue)")
    }

    private static func rectText(_ rect: NSRect) -> String {
        "\(Int(rect.origin.x)),\(Int(rect.origin.y)) \(Int(rect.width))x\(Int(rect.height))"
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func mascotScreenFrame() -> NSRect {
        if let panel {
            return panel.frame
        }
        return NSRect(origin: iconOrigin, size: collapsed)
    }

    private func ensurePanel() -> NSPanel {
        if let panel {
            LauncherLog.write("mini: reusing panel")
            return panel
        }
        LauncherLog.write("mini: creating panel")
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: collapsed),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        let root = MiniFloatRootView(model: model)
        root.onExpand = { [weak self] in self?.model.showFullWindow() }
        root.onHoverChanged = { [weak self] hovering in self?.setHover(hovering) }
        root.onDragBegan = { [weak self] in
            self?.dragging = true
            self?.setHover(false)
            return self?.iconOrigin ?? .zero
        }
        root.onDragMoved = { [weak self] translation, start in self?.drag(translation, from: start) }
        root.onDragEnded = { [weak self] in
            self?.dragging = false
            self?.saveOrigin()
        }
        panel.contentView = root
        self.root = root
        self.panel = panel
        return panel
    }

    private func setHover(_ hovering: Bool) {
        guard !dragging || !hovering else { return }
        root?.showsButtons = hovering && !dragging
        root?.needsLayout = true
        applyFrame(expanded: hovering && !dragging)
    }

    private func drag(_ translation: CGSize, from start: NSPoint) {
        let screen = panel?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        iconOrigin = MiniFrame.clampedOrigin(
            x: start.x + translation.width,
            y: start.y - translation.height,
            width: collapsed.width,
            height: collapsed.height,
            screen: screen
        )
        applyFrame(expanded: false)
    }

    private func applyFrame(expanded showingButtons: Bool) {
        guard let panel else { return }
        let size = showingButtons ? expanded : collapsed
        let origin = showingButtons
            ? MiniFrame.expandedOrigin(
                iconOrigin: iconOrigin,
                collapsed: CGSize(width: collapsed.width, height: collapsed.height),
                expanded: CGSize(width: expanded.width, height: expanded.height)
            )
            : iconOrigin
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        root?.needsLayout = true
    }

    private func savedOrigin() -> NSPoint? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "claudeLauncher.miniX") != nil else { return nil }
        return NSPoint(x: defaults.double(forKey: "claudeLauncher.miniX"), y: defaults.double(forKey: "claudeLauncher.miniY"))
    }

    private func saveOrigin() {
        UserDefaults.standard.set(iconOrigin.x, forKey: "claudeLauncher.miniX")
        UserDefaults.standard.set(iconOrigin.y, forKey: "claudeLauncher.miniY")
    }
}

// MARK: - App shell

/// With the float switch on, minimize never reaches AppKit, so the real window
/// is never sent to the Dock and never deminiaturized. `holdHidden` also
/// rejects later attempts to order that window back on screen.
final class LauncherWindow: NSWindow {
    var blockMiniaturize = false
    var holdHidden = false
    var onMinimizeToMascot: (() -> Void)?

    override func miniaturize(_ sender: Any?) {
        if blockMiniaturize { return }
        if FloatPreference.enabled {
            onMinimizeToMascot?()
            return
        }
        super.miniaturize(sender)
    }

    override func performMiniaturize(_ sender: Any?) {
        if blockMiniaturize { return }
        if FloatPreference.enabled {
            onMinimizeToMascot?()
            return
        }
        super.performMiniaturize(sender)
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        if holdHidden { return }
        super.makeKeyAndOrderFront(sender)
    }

    override func orderFront(_ sender: Any?) {
        if holdHidden { return }
        super.orderFront(sender)
    }

    override func orderFrontRegardless() {
        if holdHidden { return }
        super.orderFrontRegardless()
    }

    override func makeKey() {
        if holdHidden { return }
        super.makeKey()
    }
}

private final class ShrinkEnd: NSObject, CAAnimationDelegate {
    var done: () -> Void = {}
    private var fired = false
    func animationDidStop(_ anim: CAAnimation, finished flag: Bool) {
        guard !fired else { return }
        fired = true
        done()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: LauncherWindow!
    private let model = WorkflowModel()
    private var mini: MiniFloatController?
    private var miniActive = false
    private var shrinkWindow: NSWindow?
    private var shrinkToken = 0
    private var shrinkEnd: ShrinkEnd?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        mini = MiniFloatController(model: model)
        model.requestExpand = { [weak self] in self?.showFullWindow() }
        model.requestCollapse = { [weak self] in self?.showMiniIcon() }
        LauncherLog.write("mini: callbacks installed")
        buildMenu()
        buildWindow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showFullWindow() {
        shrinkToken += 1
        shrinkWindow?.orderOut(nil)
        shrinkWindow = nil
        shrinkEnd = nil
        miniActive = false
        model.suppressFloatToggle = false
        window.holdHidden = false
        window.blockMiniaturize = false
        window.alphaValue = 1
        LauncherLog.write("mini: expanding to full window")
        mini?.hide()
        if window.isMiniaturized {
            let previous = window.animationBehavior
            window.animationBehavior = .none
            window.deminiaturize(nil)
            window.animationBehavior = previous
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showMiniIcon() {
        beginMascotHold()
        LauncherLog.write("mini: hiding main window visible=\(window.isVisible)")
        window.orderOut(nil)
        LauncherLog.write("mini: main window hidden visible=\(window.isVisible)")
        mini?.show()
        hideMainWindowIfShownAgain()
    }

    private func beginMascotHold() {
        miniActive = true
        model.suppressFloatToggle = true
        window.holdHidden = true
        window.blockMiniaturize = true
        window.alphaValue = 0
    }

    private func hideMainWindowIfShownAgain() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.miniActive else { return }
            if self.window.isVisible || self.window.isKeyWindow {
                LauncherLog.write("mini: main window shown again after collapse, hiding")
                self.window.alphaValue = 0
                self.window.orderOut(nil)
            }
        }
    }

    private func minimizeToMascot() {
        guard !window.blockMiniaturize else { return }
        guard FloatPreference.enabled else {
            window.miniaturize(nil)
            return
        }
        LauncherLog.write("mini: minimize showing float")
        let shot = contentSnapshot()
        beginMascotHold()
        window.orderOut(nil)
        mini?.show()
        hideMainWindowIfShownAgain()
        guard let shot else {
            LauncherLog.write("mini: dock animation finished, showing only mascot")
            return
        }
        playDockShrink(image: shot.image, from: shot.frame)
    }

    private func contentSnapshot() -> (image: NSImage, frame: NSRect)? {
        guard let view = window.contentView, window.isVisible else { return nil }
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        view.cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        let screen = window.convertToScreen(view.convert(bounds, to: nil))
        return (image, screen)
    }

    /// Public Dock geometry only: the reserved edge of the screen that holds the window.
    private func dockTarget(near windowFrame: NSRect) -> NSRect {
        let screen = NSScreen.screens.first { $0.frame.intersects(windowFrame) } ?? NSScreen.main
        guard let screen else {
            return NSRect(x: windowFrame.midX - 27, y: max(0, windowFrame.minY - 70), width: 54, height: 54)
        }
        let full = screen.frame
        let visible = screen.visibleFrame
        let bottom = visible.minY - full.minY
        let top = full.maxY - visible.maxY
        let left = visible.minX - full.minX
        let right = full.maxX - visible.maxX
        let side: CGFloat = 54
        let x = min(max(full.midX - side / 2, full.minX + 8), full.maxX - side - 8)
        let y = min(max(full.midY - side / 2, full.minY + 8), full.maxY - side - 8)
        if bottom >= 12 && bottom >= top && bottom >= left && bottom >= right {
            return NSRect(x: x, y: full.minY + max(2, (bottom - side) / 2), width: side, height: side)
        }
        if top >= 12 && top >= left && top >= right {
            return NSRect(x: x, y: full.maxY - side - max(2, (top - side) / 2), width: side, height: side)
        }
        if left >= 12 && left >= right {
            return NSRect(x: full.minX + max(2, (left - side) / 2), y: y, width: side, height: side)
        }
        if right >= 12 {
            return NSRect(x: full.maxX - side - max(2, (right - side) / 2), y: y, width: side, height: side)
        }
        return NSRect(x: x, y: full.minY + 4, width: side, height: side)
    }

    /// The previous shrink resized an NSWindow and an NSImageView every frame, which stuttered.
    /// This leaves the overlay window fixed and only transforms one layer toward the Dock.
    private func playDockShrink(image: NSImage, from start: NSRect) {
        shrinkWindow?.orderOut(nil)
        let screen = NSScreen.screens.first { $0.frame.intersects(start) } ?? NSScreen.main
        let hostFrame = screen?.frame ?? start
        let target = dockTarget(near: start)
        let panel = NSPanel(
            contentRect: hostFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let host = NSView(frame: NSRect(origin: .zero, size: hostFrame.size))
        host.wantsLayer = true
        panel.contentView = host
        let picture = CALayer()
        picture.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        picture.contentsGravity = .resize
        picture.contentsScale = window.backingScaleFactor
        picture.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        let localStart = NSRect(
            x: start.minX - hostFrame.minX,
            y: start.minY - hostFrame.minY,
            width: start.width,
            height: start.height
        )
        let localTarget = NSRect(
            x: target.minX - hostFrame.minX,
            y: target.minY - hostFrame.minY,
            width: target.width,
            height: target.height
        )
        picture.bounds = NSRect(origin: .zero, size: localStart.size)
        picture.position = CGPoint(x: localStart.midX, y: localStart.midY)
        host.layer?.addSublayer(picture)
        shrinkWindow = panel
        shrinkToken += 1
        let token = shrinkToken
        let uniform = min(localTarget.width / max(localStart.width, 1), localTarget.height / max(localStart.height, 1))
        let end = CATransform3DMakeScale(uniform, uniform, 1)
        let endPosition = CGPoint(x: localTarget.midX, y: localTarget.midY)
        let watcher = ShrinkEnd()
        watcher.done = { [weak self] in
            panel.orderOut(nil)
            guard let self, token == self.shrinkToken else { return }
            if self.shrinkWindow === panel { self.shrinkWindow = nil }
            self.shrinkEnd = nil
            LauncherLog.write("mini: dock animation finished, showing only mascot")
        }
        shrinkEnd = watcher
        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = NSValue(point: picture.position)
        move.toValue = NSValue(point: endPosition)
        move.duration = 0.42
        move.timingFunction = CAMediaTimingFunction(name: .easeIn)
        move.fillMode = .forwards
        move.isRemovedOnCompletion = false
        move.delegate = watcher
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        scale.toValue = NSValue(caTransform3D: end)
        scale.duration = 0.42
        scale.timingFunction = CAMediaTimingFunction(name: .easeIn)
        scale.fillMode = .forwards
        scale.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.position = endPosition
        picture.transform = end
        CATransaction.commit()
        picture.add(move, forKey: "dock-move")
        picture.add(scale, forKey: "dock-scale")
        panel.orderFrontRegardless()
    }

    private func buildMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Claude 启动助手")
        let aboutItem = appMenu.addItem(withTitle: "关于 Claude 启动助手", action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(.separator())
        let minimizeItem = appMenu.addItem(withTitle: "最小化", action: #selector(minimizeFromMenu(_:)), keyEquivalent: "m")
        minimizeItem.target = self
        let quitItem = appMenu.addItem(withTitle: "退出 Claude 启动助手", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.target = NSApp
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        NSApp.mainMenu = mainMenu
    }

    @objc private func minimizeFromMenu(_ sender: Any?) {
        window.performMiniaturize(sender)
    }

    @objc private func showAbout() {
        let credits = NSMutableAttributedString(
            string: "联系邮箱：roylau3366@gmail.com",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        let emailRange = (credits.string as NSString).range(of: "roylau3366@gmail.com")
        credits.addAttributes([
            .link: URL(string: "mailto:roylau3366@gmail.com")!,
            .foregroundColor: NSColor.linkColor
        ], range: emailRange)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    private func buildWindow() {
        let hosting = NSHostingController(rootView: ContentView(model: model))
        let window = LauncherWindow(
            contentRect: NSRect(x: 0, y: 0, width: 372, height: 680),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.onMinimizeToMascot = { [weak self] in
            self?.minimizeToMascot()
        }
        self.window = window
        window.contentViewController = hosting
        window.title = "Claude 启动助手"
        window.titleVisibility = .hidden
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        hosting.view.layoutSubtreeIfNeeded()
        let fitted = hosting.view.fittingSize
        if fitted.width > 200 && fitted.height > 200 {
            window.setContentSize(fitted)
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        guard (notification.object as? LauncherWindow) === window, FloatPreference.enabled else { return }
        LauncherLog.write("mini: main window miniaturized while float is on, ordering out without deminiaturize")
        beginMascotHold()
        window.orderOut(nil)
        mini?.show()
        hideMainWindowIfShownAgain()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard miniActive, (notification.object as? NSWindow) === window else { return }
        LauncherLog.write("mini: main window became key, hiding")
        window.alphaValue = 0
        window.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showFullWindow()
        return true
    }
}

// MARK: - Command-line modes

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTests())
}

if CommandLine.arguments.contains("--check-current-ip") {
    switch IPDetector.detect() {
    case .success(let result):
        print("ip=\(result.trace.ip)")
        print("country_code=\(result.trace.countryCode)")
        print("location=\(result.locationDisplay)")
        print("allowed_to_launch=\(result.trace.isSupportedRegion ? "yes" : "no")")
        exit(0)
    case .failure(let error):
        fputs("IP CHECK FAILED: \(error.localizedDescription)\n", stderr)
        exit(2)
    }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.run()
