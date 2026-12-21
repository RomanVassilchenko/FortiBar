import Foundation
import Darwin

nonisolated enum SudoersStatus: Equatable {
    /// The helper is installed, current, and sudo runs it without a password
    case managed
    /// Works, but openfortivpn at the configured path is another build than the helper's copy
    /// (e.g. after `brew upgrade`): updating installs the new one
    case openfortivpnChanged
    /// A rule from an earlier version (openfortivpn run directly as root) or an older helper:
    /// connections fail until it is updated
    case outdated
    /// sudo would ask for a password
    case missing
    /// Not set up, and there is no openfortivpn to set it up with
    case binaryNotFound

    /// Connections can start
    var isUsable: Bool { self == .managed || self == .openfortivpnChanged }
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

/// Manages the root helper and the one sudo rule that runs it without a password prompt.
///
/// sudo never runs openfortivpn, route or kill directly: openfortivpn accepts options and config
/// keys that load code as root (`--pppd-plugin`, `pinentry`, …), and Homebrew's files are writable
/// by the user. Instead the rule allows only `fortibar-helper`, a root-owned script that checks every
/// argument and config line, next to a root-owned copy of openfortivpn and its Homebrew libraries.
final class SudoersManager {
    static let shared = SudoersManager()

    /// Files in sudoers.d whose name contains a dot are ignored by sudo, so no extension here.
    static let rulePath = "/etc/sudoers.d/fortibar"

    /// Root-owned, in a root-owned parent: nothing in it can be changed without administrator rights
    static let helperDirectory = "/Library/PrivilegedHelperTools/com.romanvassilchenko.FortiBar"
    static let helperPath = helperDirectory + "/fortibar-helper"
    static let helperOpenfortivpnPath = helperDirectory + "/openfortivpn"
    /// Bump when `helperScript` changes: installed helpers with another version show "Update…"
    static let helperVersion = 1
    /// Exit status of `fortibar-helper stop` for a pid that is not a FortiBar tunnel process
    static let helperRefusedStatus: Int32 = 3

    private init() {}

    /// Cached sudoers probe results, keyed by the files' metadata and a short TTL so opening
    /// the menu bar panel does not spawn `sudo` on every click.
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
        var helper: FileFingerprint?
        var helperOpenfortivpn: FileFingerprint?

        static func current(legacyRulePath: String) -> EnvironmentFingerprint {
            EnvironmentFingerprint(
                sudoers: .of("/etc/sudoers"),
                sudoersDir: .of("/etc/sudoers.d"),
                rule: .of(SudoersManager.rulePath),
                legacyRule: .of(legacyRulePath),
                helper: .of(SudoersManager.helperPath),
                helperOpenfortivpn: .of(SudoersManager.helperOpenfortivpnPath)
            )
        }
    }

    private nonisolated struct StatusCacheEntry {
        var binaryPath: String?
        /// stat follows the symlink: a `brew upgrade` changes it
        var binary: FileFingerprint?
        var fingerprint: EnvironmentFingerprint
        var status: SudoersStatus
        var checkedAt: Date
    }

    private nonisolated struct AllowedCacheEntry {
        var fingerprint: EnvironmentFingerprint
        var allowed: Bool
        var checkedAt: Date
    }

    private nonisolated final class ProbeCache: @unchecked Sendable {
        private let lock = NSLock()
        private var statusEntry: StatusCacheEntry?
        private var allowedEntry: AllowedCacheEntry?

        func status(binaryPath: String?, binary: FileFingerprint?, fingerprint: EnvironmentFingerprint, now: Date, ttl: TimeInterval) -> SudoersStatus? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = statusEntry,
                  entry.binaryPath == binaryPath,
                  entry.binary == binary,
                  entry.fingerprint == fingerprint,
                  now.timeIntervalSince(entry.checkedAt) < ttl else { return nil }
            return entry.status
        }

        func storeStatus(_ entry: StatusCacheEntry) {
            lock.lock()
            statusEntry = entry
            lock.unlock()
        }

        func allowed(fingerprint: EnvironmentFingerprint, now: Date, ttl: TimeInterval) -> Bool? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = allowedEntry,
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

    /// `sudo` arguments that run one helper command, e.g. `["route", "add", cidr, "ppp0"]`.
    static func helperArguments(_ command: [String]) -> [String] {
        ["-n", helperPath] + command
    }

    /// Blocking: runs sudo, call it off the main thread.
    /// `binaryPath`: the openfortivpn to install from (Settings › General), nil if not found.
    func status(for binaryPath: String?) -> SudoersStatus {
        let now = Date()
        let fingerprint = EnvironmentFingerprint.current(legacyRulePath: LegacyMigration.legacySudoersRulePath)
        let binary = binaryPath.flatMap(FileFingerprint.of)
        if let cached = cache.status(binaryPath: binaryPath, binary: binary, fingerprint: fingerprint, now: now, ttl: Self.cacheTTL) {
            return cached
        }

        let computed: SudoersStatus
        if probeHelper(fingerprint: fingerprint, now: now) {
            computed = binaryPath.map(Self.helperHasSameBuild) == false ? .openfortivpnChanged : .managed
        } else if fingerprint.rule != nil || fingerprint.legacyRule != nil || fingerprint.helper != nil {
            computed = .outdated
        } else {
            computed = binaryPath == nil ? .binaryNotFound : .missing
        }

        cache.storeStatus(StatusCacheEntry(
            binaryPath: binaryPath,
            binary: binary,
            fingerprint: fingerprint,
            status: computed,
            checkedAt: now
        ))
        return computed
    }

    /// Blocking: true when sudo runs the current helper without a password.
    func helperReady() -> Bool {
        probeHelper(fingerprint: .current(legacyRulePath: LegacyMigration.legacySudoersRulePath), now: Date())
    }

    private func probeHelper(fingerprint: EnvironmentFingerprint, now: Date) -> Bool {
        if let cached = cache.allowed(fingerprint: fingerprint, now: now, ttl: Self.cacheTTL) {
            return cached
        }
        let result = Subprocess.run("/usr/bin/sudo", Self.helperArguments(["version"]), timeout: 10)
        let allowed = result.status == 0
            && result.output.trimmingCharacters(in: .whitespacesAndNewlines) == "fortibar-helper \(Self.helperVersion)"
        cache.storeAllowed(AllowedCacheEntry(fingerprint: fingerprint, allowed: allowed, checkedAt: now))
        return allowed
    }

    /// The helper's copy has relocated libraries, so files never match: compare what they report.
    private static func helperHasSameBuild(as binaryPath: String) -> Bool {
        let installed = Subprocess.run(helperOpenfortivpnPath, ["--version"], timeout: 5)
        let configured = Subprocess.run(binaryPath, ["--version"], timeout: 5)
        return installed.status == 0 && configured.status == 0 && installed.output == configured.output
    }

    static func needsPassword(_ sudoOutput: String) -> Bool {
        sudoOutput.contains("a password is required") || sudoOutput.contains("may not run sudo")
            // A user with only the helper rule is refused outright for other commands
            || sudoOutput.contains("is not allowed to execute")
    }

    /// The sudoers line written by `install`: the helper, with any arguments (it checks them itself).
    static func ruleContent(user: String) -> String {
        "\(user) ALL = (root) NOPASSWD: \(helperPath)"
    }

    /// Blocking: shows the macOS administrator password dialog.
    func install(binaryPath: String) throws {
        let user = NSUserName()
        guard user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            throw SudoersError.invalidUsername(user)
        }
        // The path ends up inside single quotes, so keep it to safe characters
        guard binaryPath.range(of: "^/[A-Za-z0-9._/+@-]+$", options: .regularExpression) != nil else {
            throw SudoersError.invalidPath(binaryPath)
        }
        try runAsAdministrator(
            Self.installScript(user: user, binaryPath: binaryPath),
            prompt: "FortiBar wants to install its helper, so the VPN tunnel can start without asking for your password."
        )
        invalidateCache()
    }

    /// Runs as root. Builds the helper directory next to its final place, then swaps it in:
    /// the helper script, an empty OpenSSL config, and openfortivpn with every Homebrew library
    /// it loads copied in and relinked (`@executable_path/lib`), then re-signed ad hoc.
    static func installScript(user: String, binaryPath: String) -> String {
        let helper = Data(helperScript.utf8).base64EncodedString()
        let parent = (helperDirectory as NSString).deletingLastPathComponent
        return #"""
        set -e
        d=\#(helperDirectory)
        t=$(/usr/bin/mktemp -d \#(parent)/.fortibar.XXXXXX)
        r=$(/usr/bin/mktemp)
        trap '/bin/rm -rf "$t" "$r"' EXIT
        /bin/echo '\#(helper)' | /usr/bin/base64 -D > "$t/fortibar-helper"
        : > "$t/openssl.cnf"
        /bin/cp '\#(binaryPath)' "$t/openfortivpn"
        /bin/chmod 755 "$t/openfortivpn"
        /bin/mkdir "$t/lib"
        /usr/bin/otool -L "$t/openfortivpn" > /dev/null || { echo 'Could not inspect openfortivpn: install the Xcode Command Line Tools (xcode-select --install)' >&2; exit 1; }
        relocate() {
            for dep in $(/usr/bin/otool -L "$1" | /usr/bin/awk 'NR > 1 { print $1 }'); do
                case "$dep" in /opt/homebrew/*|/usr/local/*|/opt/local/*) ;; *) continue ;; esac
                name=$(/usr/bin/basename "$dep")
                /usr/bin/install_name_tool -change "$dep" "$2/$name" "$1" 2> /dev/null
                if [ ! -e "$t/lib/$name" ]; then
                    /bin/cp "$dep" "$t/lib/$name"
                    /bin/chmod 644 "$t/lib/$name"
                    /usr/bin/install_name_tool -id "@loader_path/$name" "$t/lib/$name" 2> /dev/null
                    relocate "$t/lib/$name" @loader_path
                fi
            done
        }
        relocate "$t/openfortivpn" @executable_path/lib
        if /usr/bin/find "$t" -type f \( -name openfortivpn -o -name '*.dylib' \) -exec /usr/bin/otool -L {} + | /usr/bin/grep -Eq '^[[:space:]]+(/opt/homebrew|/usr/local|/opt/local|@rpath)/'; then
            echo 'openfortivpn loads libraries FortiBar cannot copy' >&2; exit 1
        fi
        /usr/bin/find "$t" -type f \( -name openfortivpn -o -name '*.dylib' \) -exec /usr/bin/codesign -f -s - {} \; 2> /dev/null
        /usr/sbin/chown -R root:wheel "$t"
        /bin/chmod 755 "$t" "$t/lib" "$t/fortibar-helper"
        /bin/chmod 644 "$t/openssl.cnf"
        "$t/openfortivpn" --version > /dev/null
        /bin/echo '\#(ruleContent(user: user))' > "$r"
        /usr/sbin/visudo -cf "$r" > /dev/null
        /bin/rm -rf "$d"
        /bin/mv "$t" "$d"
        /usr/bin/install -m 0440 -o root -g wheel "$r" \#(rulePath)
        /bin/rm -f \#(LegacyMigration.legacySudoersRulePath)
        """#
    }

    /// Blocking: shows the macOS administrator password dialog.
    func remove() throws {
        try runAsAdministrator(
            "/bin/rm -f \(Self.rulePath) \(LegacyMigration.legacySudoersRulePath) && /bin/rm -rf \(Self.helperDirectory)",
            prompt: "FortiBar wants to remove its helper and sudo rule."
        )
        invalidateCache()
    }

    /// The root helper. sudo runs it with a clean environment; nothing reaches openfortivpn,
    /// pppd, route or kill without passing the checks here.
    ///
    /// - `version`: prints `fortibar-helper <version>` (the app's setup check)
    /// - `connect [--no-routes --no-dns]`: openfortivpn with the config read from stdin. Only the
    ///   keys FortiBar writes pass: others (`pppd-plugin`, `pinentry`, `user-key`, …) run code as root
    /// - `stop <pid>`: SIGKILL, only for this openfortivpn or a pppd it started
    /// - `route add|change|delete <a.b.c.d/n> <pppN>`
    static let helperScript = #"""
    #!/bin/sh
    # FortiBar helper: run as root through sudo (/etc/sudoers.d/fortibar). Installed by FortiBar,
    # Settings > Permission. Checks every argument itself: the sudo rule allows any.
    set -u
    PATH=/usr/bin:/bin:/usr/sbin:/sbin
    export PATH
    dir=\#(helperDirectory)

    die() { echo "fortibar-helper: $1" >&2; exit "${2:-2}"; }
    # Printable characters only (no line breaks), then an extended regex
    valid() {
        case "$1" in *[![:print:]]*|'') return 1 ;; esac
        printf '%s\n' "$1" | LC_ALL=C /usr/bin/grep -Eq "$2"
    }

    case "${1:-}" in
    version)
        [ $# -eq 1 ] || die "usage: version"
        echo "fortibar-helper \#(helperVersion)"
        ;;
    connect)
        shift
        case "$*" in
            '') flags= ;;
            '--no-routes --no-dns') flags='--no-routes --no-dns' ;;
            *) die "connect takes no options but --no-routes --no-dns" ;;
        esac
        conf=$(/usr/bin/head -c 16384)
        if printf '%s\n' "$conf" | LC_ALL=C /usr/bin/grep -Evq '^(host|port|username|password|trusted-cert) = .*$'; then
            die "unsupported line in the configuration"
        fi
        printf '%s\n' "$conf" | LC_ALL=C /usr/bin/grep -q '^host = ' || die "no host in the configuration"
        # Homebrew's OpenSSL config (it can load modules) and CA store are writable by the user
        OPENSSL_CONF="$dir/openssl.cnf"
        OPENSSL_MODULES="$dir/lib"
        SSL_CERT_FILE=/etc/ssl/cert.pem
        SSL_CERT_DIR=/etc/ssl/certs
        export OPENSSL_CONF OPENSSL_MODULES SSL_CERT_FILE SSL_CERT_DIR
        # exec: sudo relays SIGTERM straight to openfortivpn, which then restores routes and DNS
        exec "$dir/openfortivpn" -c /dev/fd/3 $flags 3<<EOF
    $conf
    EOF
        ;;
    stop)
        [ $# -eq 2 ] && valid "$2" '^[1-9][0-9]{0,6}$' || die "usage: stop <pid>"
        comm=$(/bin/ps -o comm= -p "$2") || die "No such process" 1
        case "$comm" in
            "$dir/openfortivpn") ;;
            /usr/sbin/pppd)
                parent=$(/bin/ps -o ppid= -p "$2" | /usr/bin/tr -d ' ')
                [ "$(/bin/ps -o comm= -p "$parent")" = "$dir/openfortivpn" ] || die "not a FortiBar tunnel process" 3
                ;;
            *) die "not a FortiBar tunnel process" 3 ;;
        esac
        exec /bin/kill -KILL "$2"
        ;;
    route)
        [ $# -eq 4 ] || die "usage: route add|change|delete <network/prefix> <pppN>"
        case "$2" in add|change|delete) ;; *) die "route: add, change or delete" ;; esac
        valid "$3" '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$' || die "route: not an IPv4 network: $3"
        valid "$4" '^ppp[0-9]{1,3}$' || die "route: not a ppp interface: $4"
        exec /sbin/route -n "$2" -net "$3" -interface "$4"
        ;;
    *)
        die "usage: version | connect | stop <pid> | route ..."
        ;;
    esac
    """#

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
