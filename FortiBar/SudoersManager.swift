import Foundation
import Darwin

nonisolated enum SudoersStatus: Equatable {
    /// Rule installed by FortiBar and matching the current openfortivpn path
    case managed
    /// Passwordless sudo works, but through a rule FortiBar did not install
    case external
    /// Passwordless sudo works through the rule of the app's former name (OpenFortiMac):
    /// installing again moves it to the current name
    case legacyRule
    /// Rule installed by FortiBar, but for a different openfortivpn path
    case outdated
    /// openfortivpn is allowed, but a server uses static routes and /sbin/route is not
    case routesMissing
    /// openfortivpn is allowed, but the force-stop rule (/bin/kill -KILL) is not:
    /// a hung tunnel cannot be stopped. Rules installed before 1.6 lack it.
    case forceStopMissing
    /// sudo would ask for a password
    case missing
    case binaryNotFound
}

enum SudoersError: LocalizedError {
    case cancelled
    case invalidUsername(String)
    case invalidPath(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Cancelled"
        case .invalidUsername(let name):
            return "Unsupported characters in username \"\(name)\""
        case .invalidPath(let path):
            return "Unsupported characters in openfortivpn path \"\(path)\""
        case .failed(let message):
            return message
        }
    }
}

/// Manages the sudoers rule that lets openfortivpn run as root without a password prompt.
final class SudoersManager {
    static let shared = SudoersManager()

    /// Files in sudoers.d whose name contains a dot are ignored by sudo, so no extension here.
    static let rulePath = "/etc/sudoers.d/fortibar"

    private init() {}

    /// Cached sudoers probe results, keyed by the files' metadata and a short TTL so opening
    /// the menu bar panel does not spawn three `sudo` processes on every click.
    private nonisolated struct FileFingerprint: Equatable {
        var dev: dev_t
        var ino: ino_t
        var size: off_t
        var mtimeSec: Int
        var mtimeNsec: Int

        static func of(_ path: String) -> FileFingerprint? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return FileFingerprint(
                dev: info.st_dev,
                ino: info.st_ino,
                size: info.st_size,
                mtimeSec: info.st_mtimespec.tv_sec,
                mtimeNsec: info.st_mtimespec.tv_nsec
            )
        }
    }

    private nonisolated struct EnvironmentFingerprint: Equatable {
        var sudoers: FileFingerprint?
        var sudoersDir: FileFingerprint?
        var rule: FileFingerprint?
        var legacyRule: FileFingerprint?

        static func current(rulePath: String, legacyPath: String) -> EnvironmentFingerprint {
            EnvironmentFingerprint(
                sudoers: .of("/etc/sudoers"),
                sudoersDir: .of("/etc/sudoers.d"),
                rule: .of(rulePath),
                legacyRule: .of(legacyPath)
            )
        }
    }

    private nonisolated struct StatusCacheEntry {
        var binaryPath: String
        var needsRoutes: Bool
        var fingerprint: EnvironmentFingerprint
        var status: SudoersStatus
        var checkedAt: Date
    }

    private nonisolated struct AllowedCacheEntry {
        var binaryPath: String
        var fingerprint: EnvironmentFingerprint
        var allowed: Bool
        var checkedAt: Date
    }

    private nonisolated final class ProbeCache: @unchecked Sendable {
        private let lock = NSLock()
        private var statusEntry: StatusCacheEntry?
        private var allowedEntry: AllowedCacheEntry?

        func status(binaryPath: String, needsRoutes: Bool, fingerprint: EnvironmentFingerprint, now: Date, ttl: TimeInterval) -> SudoersStatus? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = statusEntry,
                  entry.binaryPath == binaryPath,
                  entry.needsRoutes == needsRoutes,
                  entry.fingerprint == fingerprint,
                  now.timeIntervalSince(entry.checkedAt) < ttl else { return nil }
            return entry.status
        }

        func storeStatus(_ entry: StatusCacheEntry) {
            lock.lock()
            statusEntry = entry
            lock.unlock()
        }

        func allowed(binaryPath: String, fingerprint: EnvironmentFingerprint, now: Date, ttl: TimeInterval) -> Bool? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = allowedEntry,
                  entry.binaryPath == binaryPath,
                  entry.fingerprint == fingerprint,
                  now.timeIntervalSince(entry.checkedAt) < ttl else { return nil }
            return entry.allowed
        }

        func storeAllowed(_ entry: AllowedCacheEntry) {
            lock.lock()
            allowedEntry = entry
            lock.unlock()
        }

        func invalidate() {
            lock.lock()
            statusEntry = nil
            allowedEntry = nil
            lock.unlock()
        }
    }

    private static let cacheTTL: TimeInterval = 60
    private nonisolated let cache = ProbeCache()

    /// Clears cached sudoers checks (called after install/remove or an unexpected sudo failure).
    nonisolated func invalidateCache() {
        cache.invalidate()
    }

    /// The only route commands the rule allows: network routes bound to a ppp interface.
    /// Argument wildcards keep the rule readable; values are CIDR-checked before use.
    static let routeCommands = ["add", "change", "delete"].map { "/sbin/route -n \($0) -net * -interface ppp*" }

    /// Last resort for a hung openfortivpn/pppd that ignores SIGTERM: SIGKILL one pid as root.
    /// One pattern per pid length (2 to 5 digits, macOS pids stay below 99999) instead of
    /// `[0-9]*`: a sudoers `*` also matches spaces, so `kill -KILL 1 -1` (every process) would pass.
    /// Pids 1–9 (launchd and early daemons) never match.
    static let forceStopCommands = (1...4).map { extraDigits in
        "/bin/kill -KILL [1-9]" + String(repeating: "[0-9]", count: extraDigits)
    }

    /// A pid that can never exist (PID_MAX is 99999, pids stay below it) but matches the rule.
    static let forceStopProbePID: Int32 = 99_999

    /// Blocking: runs sudo, call it off the main thread.
    /// `needsRoutes`: some server installs static routes, so /sbin/route must be allowed too.
    func status(for binaryPath: String?, needsRoutes: Bool = ConfigManager.shared.config.needsRoutePermission) -> SudoersStatus {
        guard let binaryPath = binaryPath else { return .binaryNotFound }

        let now = Date()
        let fingerprint = EnvironmentFingerprint.current(rulePath: Self.rulePath, legacyPath: LegacyMigration.legacySudoersRulePath)
        if let cached = cache.status(binaryPath: binaryPath, needsRoutes: needsRoutes, fingerprint: fingerprint, now: now, ttl: Self.cacheTTL) {
            return cached
        }

        let ruleInstalled = fingerprint.rule != nil
        let legacyInstalled = fingerprint.legacyRule != nil
        let allowed = probeAllowed(binaryPath: binaryPath, fingerprint: fingerprint, now: now)

        let computed: SudoersStatus
        if allowed && needsRoutes && !routesAllowed() {
            computed = .routesMissing
        } else if allowed && !legacyInstalled && !forceStopAllowed() {
            // The legacy rule never had it, and its status already asks for an update
            computed = .forceStopMissing
        } else {
            switch (allowed, ruleInstalled) {
            case (true, true): computed = legacyInstalled ? .legacyRule : .managed
            case (true, false): computed = legacyInstalled ? .legacyRule : .external
            case (false, true): computed = .outdated
            case (false, false): computed = legacyInstalled ? .outdated : .missing
            }
        }

        cache.storeStatus(StatusCacheEntry(
            binaryPath: binaryPath,
            needsRoutes: needsRoutes,
            fingerprint: fingerprint,
            status: computed,
            checkedAt: now
        ))
        return computed
    }

    /// Runs the binary through `sudo -n` (never prompts) with a harmless flag.
    /// `sudo -l` is not enough: for administrators it also lists commands that still need a password.
    func isAllowed(binaryPath: String) -> Bool {
        let fingerprint = EnvironmentFingerprint.current(rulePath: Self.rulePath, legacyPath: LegacyMigration.legacySudoersRulePath)
        return probeAllowed(binaryPath: binaryPath, fingerprint: fingerprint, now: Date())
    }

    private func probeAllowed(binaryPath: String, fingerprint: EnvironmentFingerprint, now: Date) -> Bool {
        if let cached = cache.allowed(binaryPath: binaryPath, fingerprint: fingerprint, now: now, ttl: Self.cacheTTL) {
            return cached
        }

        let result = Subprocess.run("/usr/bin/sudo", ["-n", binaryPath, "--version"])
        let allowed = result.status == 0 && !Self.needsPassword(result.output)

        cache.storeAllowed(AllowedCacheEntry(
            binaryPath: binaryPath,
            fingerprint: fingerprint,
            allowed: allowed,
            checkedAt: now
        ))
        return allowed
    }

    /// Deletes a route that cannot exist (TEST-NET-1 on a ppp unit that is never created):
    /// sudo either asks for a password or runs route, which then fails harmlessly.
    func routesAllowed() -> Bool {
        let result = Subprocess.run("/usr/bin/sudo", ["-n", "/sbin/route", "-n", "delete", "-net", "192.0.2.0/24", "-interface", "ppp999"])
        return !Self.needsPassword(result.output)
    }

    /// SIGKILLs a pid that cannot exist: sudo either refuses or runs kill, which reports
    /// "No such process". Nothing is ever killed.
    func forceStopAllowed() -> Bool {
        let result = Subprocess.run("/usr/bin/sudo", ["-n", "/bin/kill", "-KILL", String(Self.forceStopProbePID)])
        return Self.forceStopProbeSucceeded(status: result.status, output: result.output)
    }

    /// Only positive evidence counts: kill ran (and found no such process), sudo did not refuse.
    static func forceStopProbeSucceeded(status: Int32, output: String) -> Bool {
        guard !needsPassword(output) else { return false }
        return status == 0 || output.contains("No such process")
    }

    /// `sudo -n /bin/kill -KILL <pid>` arguments, or nil if the pid is outside what the rule allows
    /// (10...99998): never build a kill command from anything else.
    static func forceStopArguments(pid: Int32) -> [String]? {
        guard pid >= 10, pid < forceStopProbePID else { return nil }
        return ["-n", "/bin/kill", "-KILL", String(pid)]
    }

    static func needsPassword(_ sudoOutput: String) -> Bool {
        sudoOutput.contains("a password is required") || sudoOutput.contains("may not run sudo")
            // A user with only the openfortivpn rule is refused outright for other commands
            || sudoOutput.contains("is not allowed to execute")
    }

    /// The sudoers file content written by `install`.
    static func ruleContent(user: String, binaryPath: String, includeRoutes: Bool) -> [String] {
        var lines = [
            "\(user) ALL = (root) NOPASSWD: \(binaryPath)",
            "\(user) ALL = (root) NOPASSWD: " + forceStopCommands.joined(separator: ", "),
        ]
        if includeRoutes {
            lines.append("\(user) ALL = (root) NOPASSWD: " + routeCommands.joined(separator: ", "))
        }
        return lines
    }

    /// Blocking: shows the macOS administrator password dialog.
    /// `includeRoutes`: also allow /sbin/route for servers with static routes.
    func install(binaryPath: String, includeRoutes: Bool = ConfigManager.shared.config.needsRoutePermission) throws {
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            throw SudoersError.invalidUsername(user)
        }
        // The path ends up inside single quotes and in a sudoers Cmnd, so keep it to safe characters
        guard binaryPath.range(of: "^/[A-Za-z0-9._/+-]+$", options: .regularExpression) != nil else {
            throw SudoersError.invalidPath(binaryPath)
        }

        let lines = Self.ruleContent(user: user, binaryPath: binaryPath, includeRoutes: includeRoutes)
            .map { "'\($0)'" }
            .joined(separator: " ")
        // Runs as root: the temp file is created by root, validated by visudo, then installed read-only
        let script = """
        t=$(/usr/bin/mktemp) && \
        printf '%s\\n' \(lines) > "$t" && \
        /usr/sbin/visudo -cf "$t" && \
        /usr/bin/install -m 0440 -o root -g wheel "$t" \(Self.rulePath) && \
        /bin/rm -f \(LegacyMigration.legacySudoersRulePath); \
        r=$?; /bin/rm -f "$t"; exit $r
        """

        try runAsAdministrator(script, prompt: "FortiBar wants to allow openfortivpn to start the VPN tunnel (and to force-stop it if it hangs) without asking for your password.")
        invalidateCache()
    }

    /// Blocking: shows the macOS administrator password dialog.
    func remove() throws {
        try runAsAdministrator("/bin/rm -f \(Self.rulePath) \(LegacyMigration.legacySudoersRulePath)", prompt: "FortiBar wants to remove its openfortivpn sudo rule.")
        invalidateCache()
    }

    // MARK: - Helpers

    private func runAsAdministrator(_ script: String, prompt: String) throws {
        try Self.runAsAdministrator(script, prompt: prompt, fallbackError: "Could not change the sudo rule")
    }

    /// Blocking: runs a shell script as root through the standard macOS authorization dialog.
    /// osascript runs as a separate process, so the hardened runtime needs no Apple Events entitlement.
    /// Throws `SudoersError.cancelled` when the user closes the dialog. Every value interpolated
    /// into `script` must already be validated and quoted by the caller.
    static func runAsAdministrator(_ script: String, prompt: String, fallbackError: String) throws {
        let source = "do shell script \(appleScriptString(script)) with prompt \(appleScriptString(prompt)) with administrator privileges"
        let result = Subprocess.run("/usr/bin/osascript", ["-e", source])

        guard result.status != 0 else { return }

        // -128 is "User canceled" in the authorization dialog
        if result.output.contains("(-128)") {
            throw SudoersError.cancelled
        }
        throw SudoersError.failed(cleanOsascriptError(result.output, fallback: fallbackError))
    }

    private static func appleScriptString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Turns "0:123: execution error: <message> (1)" into "<message>".
    private static func cleanOsascriptError(_ output: String, fallback: String) -> String {
        var message = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = message.range(of: "execution error: ") {
            message = String(message[range.upperBound...])
        }
        if let range = message.range(of: #" \(-?\d+\)$"#, options: .regularExpression) {
            message.removeSubrange(range)
        }
        return message.isEmpty ? fallback : message
    }
}
