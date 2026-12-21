import Foundation
import Darwin

// Pure building blocks of the tunnel monitor: health verdicts from probe results, traffic
// counters and the helpers that read them from the system. VPNManager owns the timing and
// the connections; everything here is value logic that can be tested on its own.

/// What the health check knows about a connected tunnel.
nonisolated enum TunnelHealth: Equatable {
    /// Not probed yet, switched off, or the tunnel has nothing that answers probes
    case unknown
    /// The probe target answered; round trip in milliseconds
    case good(latency: Double)
    /// Probes failed, but not often enough to call the tunnel dead
    case failing
    /// Enough probes in a row failed: the tunnel is up on paper but passes no traffic
    case unresponsive

    var isProblem: Bool {
        self == .failing || self == .unresponsive
    }
}

/// Decides from consecutive probe results whether a tunnel is alive.
///
/// A tunnel is only declared dead after it answered at least once on this connection: a
/// target that never answers (ICMP filtered, host not routed through the tunnel) would
/// otherwise restart a perfectly good tunnel in a loop. Such a target switches the check
/// off for the connection instead.
nonisolated struct HealthTracker: Equatable {
    /// Failed probes in a row that make a once-working tunnel unresponsive
    static let failureThreshold = 3
    /// Failed probes before the first success after which the target is given up on
    static let baselineAttempts = 4

    private(set) var established = false
    private(set) var consecutiveFailures = 0
    private var failuresBeforeFirstSuccess = 0

    enum Verdict: Equatable {
        case good(latency: Double)
        /// Still looking for a first answer
        case waiting
        case failing
        case unresponsive
        /// The target never answered: stop probing this connection
        case notMeasurable
        /// No reply, but traffic arrived through the tunnel since the last probe: it works
        case trafficOnly
    }

    /// Feeds one probe result (round trip in ms, nil for no reply) and returns the new verdict.
    /// `trafficSeen`: the tunnel received data since the last probe, so a lost reply proves nothing.
    mutating func record(latency: Double?, trafficSeen: Bool = false) -> Verdict {
        if let latency {
            established = true
            consecutiveFailures = 0
            return .good(latency: latency)
        }
        if trafficSeen {
            consecutiveFailures = 0
            return .trafficOnly
        }
        guard established else {
            failuresBeforeFirstSuccess += 1
            return failuresBeforeFirstSuccess >= Self.baselineAttempts ? .notMeasurable : .waiting
        }
        consecutiveFailures += 1
        return consecutiveFailures >= Self.failureThreshold ? .unresponsive : .failing
    }

    /// After wake-up or a network change the old failures say nothing about the new situation.
    mutating func resetFailures() {
        consecutiveFailures = 0
    }
}

/// Bytes through a tunnel's interface since it came up, plus the current rate.
/// The kernel counters of `getifaddrs` are 32-bit and wrap around: deltas are what is summed.
nonisolated struct TrafficAccumulator: Equatable {
    private(set) var rxBytes: UInt64 = 0
    private(set) var txBytes: UInt64 = 0
    private(set) var rxRate: Double = 0
    private(set) var txRate: Double = 0
    private var last: (rx: UInt32, tx: UInt32, date: Date)?

    static func == (lhs: TrafficAccumulator, rhs: TrafficAccumulator) -> Bool {
        lhs.rxBytes == rhs.rxBytes && lhs.txBytes == rhs.txBytes
            && lhs.rxRate == rhs.rxRate && lhs.txRate == rhs.txRate
    }

    /// Adds a sample of the raw interface counters. The first sample is the baseline.
    mutating func update(rx: UInt32, tx: UInt32, at date: Date) {
        defer { last = (rx, tx, date) }
        guard let last else { return }

        let rxDelta = UInt64(rx &- last.rx)
        let txDelta = UInt64(tx &- last.tx)
        rxBytes += rxDelta
        txBytes += txDelta

        let elapsed = date.timeIntervalSince(last.date)
        if elapsed > 0 {
            rxRate = Double(rxDelta) / elapsed
            txRate = Double(txDelta) / elapsed
        }
    }
}

nonisolated enum InterfaceCounters {
    /// Raw receive and transmit byte counters of every network interface, by name.
    static func read() -> [String: (rx: UInt32, tx: UInt32)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [:] }
        defer { freeifaddrs(list) }

        var result: [String: (rx: UInt32, tx: UInt32)] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_LINK,
                  let data = entry.pointee.ifa_data else { continue }
            let counters = data.assumingMemoryBound(to: if_data.self).pointee
            result[String(cString: entry.pointee.ifa_name)] = (counters.ifi_ibytes, counters.ifi_obytes)
        }
        return result
    }

    /// Finds the ppp interface holding the given local IPv4 address (e.g. "ppp1") via getifaddrs.
    static func pppInterface(forLocalIPv4 ip: String) -> String? {
        var target = in_addr()
        guard inet_pton(AF_INET, ip, &target) == 1 else { return nil }

        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_INET else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("ppp") else { continue }
            let sin = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            if sin.sin_addr.s_addr == target.s_addr {
                return name
            }
        }
        return nil
    }

    /// Peer IPv4 address of a point-to-point interface (e.g. "ppp0" → "169.254.2.1") via getifaddrs.
    static func peerIPv4(of interface: String) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard (entry.pointee.ifa_flags & UInt32(IFF_POINTOPOINT)) != 0,
                  let dst = entry.pointee.ifa_dstaddr,
                  Int32(dst.pointee.sa_family) == AF_INET,
                  String(cString: entry.pointee.ifa_name) == interface else { continue }
            var addr = dst.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else { continue }
            return String(cString: buffer)
        }
        return nil
    }
}

nonisolated enum TunnelProbe {
    /// Received bytes between two probes that count as proof of a working tunnel. A dead tunnel
    /// receives nothing; this stays above stray control packets.
    static let trafficProofBytes: UInt64 = 1024

    private static let hostRegex = try! NSRegularExpression(pattern: "^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$")
    private static let interfaceRegex = try! NSRegularExpression(pattern: "^[a-z]+[0-9]+$")
    private static let pppInterfaceRegex = try! NSRegularExpression(pattern: "^ppp[0-9]+$")
    private static let latencyRegex = try! NSRegularExpression(pattern: #"time[=<]\s*[0-9]+(\.[0-9]+)?"#)

    private static func matches(_ regex: NSRegularExpression, in value: String) -> Bool {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return regex.firstMatch(in: value, range: range) != nil
    }

    /// Hostnames and IPv4 addresses only: the value may be handed to /sbin/ping as an argument.
    static func isValidHost(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 253 else { return false }
        return matches(hostRegex, in: value)
    }

    /// Blocking: one ICMP echo to `host`, sent through `interface` when given.
    /// Returns the round trip in milliseconds, or nil without a reply.
    static func ping(host: String, interface: String?) -> Double? {
        guard isValidHost(host) else { return nil }
        let boundInterface = interface.flatMap { matches(interfaceRegex, in: $0) ? $0 : nil }

        // Direct non-privileged ICMP datagram socket for IPv4 avoids spawning /sbin/ping
        var addr = in_addr()
        if inet_pton(AF_INET, host, &addr) == 1 {
            switch icmpPing(address: addr, interface: boundInterface, timeout: 2.0) {
            case .replied(let ms): return ms
            case .timedOut: return nil
            case .socketUnavailable: break
            }
        }

        var arguments = ["-n", "-c", "1", "-W", "2000"]
        if let boundInterface {
            arguments += ["-b", boundInterface]
        }
        arguments.append(host)
        // The watchdog also covers a hostname lookup that never returns
        let result = Subprocess.run("/sbin/ping", arguments, timeout: 6)
        return result.status == 0 ? latency(inPingOutput: result.output) : nil
    }

    private enum ICMPResult {
        case replied(Double)
        case timedOut
        case socketUnavailable
    }

    /// One ICMP Echo Request/Reply over a non-privileged Darwin ICMP datagram socket.
    private static func icmpPing(address: in_addr, interface: String?, timeout: TimeInterval) -> ICMPResult {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { return .socketUnavailable }
        defer { close(fd) }

        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        if let interface {
            var ifIndex = if_nametoindex(interface)
            guard ifIndex != 0 else { return .timedOut }
            guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &ifIndex, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                return .socketUnavailable
            }
        }

        // 8-byte ICMP Echo Request header + 8-byte random token to match our reply
        let seq = UInt16.random(in: 1...UInt16.max)
        let token = UInt64.random(in: 1...UInt64.max)
        var packet = [UInt8](repeating: 0, count: 16)
        packet[0] = 8 // ICMP_ECHO
        packet[1] = 0 // code
        packet[4] = UInt8(truncatingIfNeeded: seq >> 8)
        packet[5] = UInt8(truncatingIfNeeded: seq)
        packet[6] = UInt8(truncatingIfNeeded: seq >> 8)
        packet[7] = UInt8(truncatingIfNeeded: seq)
        withUnsafeBytes(of: token.bigEndian) { bytes in
            for i in 0..<8 { packet[8 + i] = bytes[i] }
        }
        let sum = icmpChecksum(packet)
        packet[2] = UInt8(sum >> 8)
        packet[3] = UInt8(sum & 0xFF)

        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_addr = address

        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let sent: Int = withUnsafePointer(to: &destination) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                packet.withUnsafeBytes { raw in
                    sendto(fd, raw.baseAddress, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == packet.count else { return .timedOut }

        let deadlineNs = start + UInt64(timeout * 1_000_000_000)
        var buffer = [UInt8](repeating: 0, count: 256)

        while true {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard now < deadlineNs else { return .timedOut }
            let remainingNs = deadlineNs - now
            var tv = timeval(
                tv_sec: Int(remainingNs / 1_000_000_000),
                tv_usec: Int32((remainingNs % 1_000_000_000) / 1_000)
            )
            if tv.tv_sec == 0 && tv.tv_usec == 0 { tv.tv_usec = 1000 }
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let received = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if received < 0 {
                if errno == EINTR { continue }
                return .timedOut
            }

            // Darwin SOCK_DGRAM ICMP includes the IPv4 header before the ICMP payload
            let icmpOffset: Int
            if received >= 20, (buffer[0] >> 4) == 4 {
                icmpOffset = Int(buffer[0] & 0x0F) * 4
            } else {
                icmpOffset = 0
            }
            guard icmpOffset + 16 <= received else { continue }
            guard buffer[icmpOffset] == 0, buffer[icmpOffset + 1] == 0 else { continue } // ICMP_ECHOREPLY

            let replySeq = (UInt16(buffer[icmpOffset + 6]) << 8) | UInt16(buffer[icmpOffset + 7])
            guard replySeq == seq else { continue }

            var replyToken: UInt64 = 0
            for i in 0..<8 {
                replyToken = (replyToken << 8) | UInt64(buffer[icmpOffset + 8 + i])
            }
            guard replyToken == token else { continue }

            let elapsedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start
            return .replied(Double(elapsedNs) / 1_000_000.0)
        }
    }

    private static func icmpChecksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum += (UInt32(bytes[i]) << 8) | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count {
            sum += UInt32(bytes[i]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return ~UInt16(sum & 0xFFFF)
    }

    /// "64 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=12.345 ms" → 12.345
    static func latency(inPingOutput output: String) -> Double? {
        let nsRange = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = latencyRegex.firstMatch(in: output, range: nsRange),
              let range = Range(match.range, in: output) else { return nil }
        let digits = output[range].drop { !$0.isNumber }
        return Double(digits)
    }

    /// The far end of a point-to-point interface: "inet 10.0.0.2 --> 169.254.2.1 netmask …"
    static func peerAddress(inIfconfig output: String) -> String? {
        for line in output.components(separatedBy: .newlines) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 4, fields[0] == "inet", fields[2] == "-->" else { continue }
            let peer = String(fields[3])
            if isValidHost(peer) { return peer }
        }
        return nil
    }

    /// The peer address of a ppp interface, e.g. "ppp0" → "169.254.2.1".
    static func peerAddress(of interface: String) -> String? {
        guard matches(pppInterfaceRegex, in: interface) else { return nil }
        return InterfaceCounters.peerIPv4(of: interface)
    }
}

/// Live numbers of one connected tunnel, shown in the panel. Kept apart from `TunnelStatus`
/// so a traffic tick does not rewrite state.json for the command line tool.
nonisolated struct TunnelLive: Equatable {
    var traffic = TrafficAccumulator()
    var health: TunnelHealth = .unknown
}
