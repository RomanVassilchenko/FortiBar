import Foundation
import Combine
import Darwin
import os

private let log = Logger(subsystem: "com.romanvassilchenko.FortiBar", category: "cli")

/// Shared between the app and the `fortibar` command line tool.
///
/// The running app publishes its tunnels to `state.json` and takes commands on a private
/// Unix domain socket (see CLISocket.swift), so the CLI never touches the Keychain or root.
enum CLIProtocol {
    static let bundleIdentifier = "com.romanvassilchenko.FortiBar"

    nonisolated static var stateURL: URL {
        ConfigManager.configPath.deletingLastPathComponent().appendingPathComponent("state.json")
    }

    nonisolated static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/FortiBar/fortibar.log")
    }

    nonisolated enum Action: String, Codable {
        case connect, disconnect, disconnectAll = "disconnect-all", reloadConfig = "reload-config"
    }

    nonisolated struct State: Codable {
        var pid: Int32
        var updated: Date
        var allowMultipleConnections: Bool
        var tunnels: [Tunnel]
        /// Last failure per server id, so `connect` can report why it did not come up
        var errors: [String: ErrorEntry]

        nonisolated struct Tunnel: Codable {
            var id: String
            var name: String
            var state: String
            var ip: String?
            var interface: String?
            var since: Date?
            var routes: [String]
        }

        nonisolated struct ErrorEntry: Codable {
            var message: String
            var date: Date
        }
    }

    nonisolated static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension VPNState {
    var cliName: String {
        switch self {
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .disconnecting: return "disconnecting"
        case .reconnecting: return "reconnecting"
        }
    }
}

/// App side: executes CLI commands and keeps `state.json` current.
final class CLIBridge {
    private let vpn: VPNManager
    private var cancellables: Set<AnyCancellable> = []
    private var server: CLISocketServer?
    private let stateQueue = DispatchQueue(label: "com.romanvassilchenko.FortiBar.cli-state", qos: .utility)
    private var writeScheduled = false
    private var stopped = false

    init(vpn: VPNManager) {
        self.vpn = vpn
    }

    func start() {
        stopped = false
        // Before state.json: the CLI takes that file as the sign that commands are accepted
        let server = CLISocketServer(path: CLIProtocol.socketPath, handlerQueue: .main) { [weak self] request in
            MainActor.assumeIsolated {
                self?.execute(request) ?? .failure("FortiBar is quitting")
            }
        }
        do {
            try server.start()
            self.server = server
        } catch {
            log.error("CLI command socket unavailable: \(String(describing: error), privacy: .public)")
        }

        // @Published fires before the value changes: coalesce mutations within a run loop turn
        vpn.$tunnels.map { _ in () }
            .merge(with: vpn.$lastErrors.map { _ in () })
            .sink { [weak self] in self?.scheduleWriteState() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .configChanged)
            .sink { [weak self] _ in self?.scheduleWriteState() }
            .store(in: &cancellables)

        writeStateNow()
    }

    /// Called on quit: no state file means "app not running" to the CLI.
    /// Only reached by the instance that started the bridge (see AppDelegate).
    func stop() {
        stopped = true
        cancellables.removeAll()
        server?.stop()
        server = nil
        stateQueue.sync {
            try? FileManager.default.removeItem(at: CLIProtocol.stateURL)
        }
    }

    /// Runs one CLI command on the main queue. The outcome of connect and disconnect shows
    /// up in state.json; the response only says whether the command was accepted.
    private func execute(_ request: CLIProtocol.Request) -> CLIProtocol.Response {
        switch request.action {
        case .reloadConfig:
            // The CLI edited config.json: pick it up so the app does not overwrite it later
            ConfigManager.shared.reload()
            NotificationCenter.default.post(name: .configChanged, object: nil)
            NotificationCenter.default.post(name: .configReloaded, object: nil)
        case .disconnectAll:
            vpn.disconnectAll()
        case .disconnect:
            guard let id = request.server, !id.isEmpty else { return .failure("disconnect needs a server id") }
            vpn.disconnect(serverID: id)
        case .connect:
            guard let id = request.server,
                  ConfigManager.shared.config.servers.contains(where: { $0.id == id }) else {
                return .failure("unknown server id \"\(request.server ?? "")\"")
            }
            // The Keychain can block (e.g. an access prompt): read it off the main thread
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let password = KeychainHelper.read(for: id)
                DispatchQueue.main.async {
                    // The profile may have been edited or removed meanwhile; connect() itself
                    // ignores a server that is already connecting or connected
                    guard let self = self,
                          let server = ConfigManager.shared.config.servers.first(where: { $0.id == id }) else { return }
                    guard let password = password, !password.isEmpty else {
                        self.vpn.reportError(server: server, reason: "No saved password: set it in Settings › Servers")
                        return
                    }
                    self.vpn.connect(to: server, password: password)
                }
            }
        }
        return .success
    }

    private func scheduleWriteState() {
        guard !stopped, !writeScheduled else { return }
        writeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.writeScheduled = false
            guard !self.stopped else { return }
            self.writeStateNow()
        }
    }

    private func writeStateNow() {
        let state = CLIProtocol.State(
            pid: ProcessInfo.processInfo.processIdentifier,
            updated: Date(),
            allowMultipleConnections: ConfigManager.shared.config.allowMultipleConnections,
            tunnels: vpn.tunnels.map {
                .init(
                    id: $0.serverID,
                    name: $0.serverName,
                    state: $0.state.cliName,
                    ip: $0.assignedIP,
                    interface: $0.interface,
                    since: $0.connectedSince,
                    routes: $0.routes
                )
            },
            errors: vpn.lastErrors.mapValues { .init(message: $0.message, date: $0.date) }
        )
        let url = CLIProtocol.stateURL
        stateQueue.async {
            guard let data = try? CLIProtocol.encoder().encode(state) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// Appends log lines to ~/Library/Logs/FortiBar/fortibar.log for `fortibar logs`.
nonisolated final class LogFile: @unchecked Sendable {
    static let shared = LogFile()

    private let queue = DispatchQueue(label: "fortibar.logfile", qos: .utility)
    private let url: URL
    private let maxSize: UInt64
    private var directoryReady = false
    private var fileHandle: FileHandle?
    private var openFileID: (dev: dev_t, ino: ino_t)?

    init(url: URL = CLIProtocol.logURL, maxSize: UInt64 = 2_000_000) {
        self.url = url
        self.maxSize = maxSize
    }

    func flush() {
        queue.sync {}
    }

    func append(_ line: String) {
        append([line])
    }

    func append(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        var payload = Data()
        payload.reserveCapacity(lines.reduce(0) { $0 + $1.utf8.count + 1 })
        for line in lines {
            payload.append(contentsOf: line.utf8)
            payload.append(0x0A)
        }
        queue.async { [self] in
            writeBatch(payload)
        }
    }

    private func writeBatch(_ data: Data) {
        let fm = FileManager.default
        if !directoryReady {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            directoryReady = true
        }

        var info = stat()
        let exists = stat(url.path, &info) == 0

        if exists && UInt64(max(0, info.st_size)) > maxSize {
            closeHandle()
            let old = url.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        } else if exists, let open = openFileID, (open.dev != info.st_dev || open.ino != info.st_ino) {
            closeHandle()
        } else if !exists {
            closeHandle()
        }

        if fileHandle == nil {
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            _ = try? handle.seekToEnd()
            fileHandle = handle
            var newInfo = stat()
            if stat(url.path, &newInfo) == 0 {
                openFileID = (newInfo.st_dev, newInfo.st_ino)
            }
        }

        guard let handle = fileHandle else { return }
        do {
            // Throwing API: the legacy write(_:) raises an Objective-C exception (crash) on e.g. a full disk
            try handle.write(contentsOf: data)
        } catch {
            closeHandle()
        }
    }

    private func closeHandle() {
        try? fileHandle?.close()
        fileHandle = nil
        openFileID = nil
    }
}
