import Darwin
import Foundation
import Network
import Synchronization

/// Whether macOS lets the app reach devices on the local network (Local Network privacy).
enum LocalNetworkAccess: Equatable, Sendable {
    case allowed, denied, noLocalNetwork, undetermined
}

/// Reads the Local Network permission by opening UDP connections to two on-link addresses.
/// macOS evaluates the permission before any packet is sent, and nothing is sent: a path
/// unsatisfied for `localNetworkDenied` means denied. The default gateway is exempt from the
/// permission, so one ready connection proves nothing; two different addresses cannot both be
/// the gateway, so access is allowed only when both connections become ready.
/// While the permission is undecided the check shows the system prompt.
enum LocalNetworkProbe {
    static let systemSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!

    static func check(timeout: Duration = .seconds(15)) async -> LocalNetworkAccess {
        guard let targets = onLinkProbeAddresses() else { return .noLocalNetwork }
        let connections = targets.map { NWConnection(host: .ipv4($0), port: 9, using: .udp) }
        let result = ProbeResult(connections: connections.count)
        let timer = Task {
            try? await Task.sleep(for: timeout)
            result.finish(.undetermined)
        }
        defer {
            timer.cancel()
            connections.forEach { $0.cancel() }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                result.start(continuation)
                for connection in connections {
                    connection.pathUpdateHandler = { path in
                        if path.unsatisfiedReason == .localNetworkDenied { result.finish(.denied) }
                    }
                    connection.stateUpdateHandler = { [weak connection] state in
                        switch state {
                        case .ready:
                            result.connectionReady()
                        case .waiting, .failed:
                            if connection?.currentPath?.unsatisfiedReason == .localNetworkDenied {
                                result.finish(.denied)
                            } else if case .failed = state {
                                result.finish(.undetermined)
                            }
                        default:
                            break
                        }
                    }
                    connection.start(queue: .global(qos: .userInitiated))
                }
            }
        } onCancel: {
            result.finish(.undetermined)
        }
    }

    /// Two addresses on the subnet of the first active, non-loopback, non-tunnel IPv4 interface
    /// (Tailscale and other VPNs use point-to-point interfaces, which Local Network privacy ignores).
    private static func onLinkProbeAddresses() -> [IPv4Address]? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                  flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let netmask = entry.pointee.ifa_netmask,
                  let targets = probeTargets(address: ipv4(address), netmask: ipv4(netmask))
            else { continue }
            return targets.compactMap { target in IPv4Address(withUnsafeBytes(of: target.bigEndian) { Data($0) }) }
        }
        return nil
    }

    /// The first two host addresses of the subnet other than `address` itself, or nil for
    /// self-assigned (169.254/16) addresses and subnets too small to hold two other hosts.
    /// Addresses are in host byte order.
    static func probeTargets(address: UInt32, netmask: UInt32) -> [UInt32]? {
        guard address >> 16 != 0xA9FE, ~netmask >= 4 else { return nil }
        let network = address & netmask
        return Array((1...3).map { network | $0 }.filter { $0 != address }.prefix(2))
    }

    private static func ipv4(_ socketAddress: UnsafeMutablePointer<sockaddr>) -> UInt32 {
        socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
    }
}

/// Resumes the probe's continuation once, with whichever outcome arrives first; allowed
/// arrives once every connection is ready.
private final class ProbeResult: Sendable {
    private struct State {
        var continuation: CheckedContinuation<LocalNetworkAccess, Never>?
        var early: LocalNetworkAccess?
        var pendingConnections: Int
    }

    private let state: Mutex<State>

    init(connections: Int) {
        state = Mutex(State(pendingConnections: connections))
    }

    func start(_ continuation: CheckedContinuation<LocalNetworkAccess, Never>) {
        state.withLock { state in
            if let early = state.early { continuation.resume(returning: early) } else { state.continuation = continuation }
        }
    }

    func connectionReady() {
        let allReady = state.withLock { state in
            state.pendingConnections -= 1
            return state.pendingConnections == 0
        }
        if allReady { finish(.allowed) }
    }

    func finish(_ access: LocalNetworkAccess) {
        state.withLock { state in
            guard state.early == nil else { return }
            state.early = access
            state.continuation?.resume(returning: access)
            state.continuation = nil
        }
    }
}
