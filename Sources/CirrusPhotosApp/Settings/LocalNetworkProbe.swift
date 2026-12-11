import Darwin
import Foundation
import Network
import Synchronization

/// Whether macOS lets the app reach devices on the local network (Local Network privacy).
enum LocalNetworkAccess: Equatable, Sendable {
    case allowed, denied, noLocalNetwork, undetermined
}

/// Reads the Local Network permission by opening a UDP connection to an on-link address.
/// macOS evaluates the permission before any packet is sent, and nothing is sent: a ready
/// connection means allowed, a path unsatisfied for `localNetworkDenied` means denied.
/// While the permission is undecided the check shows the system prompt.
enum LocalNetworkProbe {
    static let systemSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!

    static func check(timeout: Duration = .seconds(15)) async -> LocalNetworkAccess {
        guard let target = onLinkProbeAddress() else { return .noLocalNetwork }
        let connection = NWConnection(host: .ipv4(target), port: 9, using: .udp)
        let result = ProbeResult()
        let timer = Task {
            try? await Task.sleep(for: timeout)
            result.finish(.undetermined)
        }
        defer {
            timer.cancel()
            connection.cancel()
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                result.start(continuation)
                connection.pathUpdateHandler = { path in
                    if path.unsatisfiedReason == .localNetworkDenied { result.finish(.denied) }
                }
                connection.stateUpdateHandler = { [weak connection] state in
                    switch state {
                    case .ready:
                        result.finish(.allowed)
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
        } onCancel: {
            result.finish(.undetermined)
        }
    }

    /// An address on the subnet of the first active, non-loopback, non-tunnel IPv4 interface
    /// (Tailscale and other VPNs use point-to-point interfaces, which Local Network privacy ignores).
    private static func onLinkProbeAddress() -> IPv4Address? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                  flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let netmask = entry.pointee.ifa_netmask,
                  let target = probeTarget(address: ipv4(address), netmask: ipv4(netmask))
            else { continue }
            return IPv4Address(withUnsafeBytes(of: target.bigEndian) { Data($0) })
        }
        return nil
    }

    /// The first host address of the subnet other than `address` itself, or nil for
    /// self-assigned (169.254/16) addresses and subnets too small to hold another host.
    /// Addresses are in host byte order.
    static func probeTarget(address: UInt32, netmask: UInt32) -> UInt32? {
        guard address >> 16 != 0xA9FE, ~netmask >= 3 else { return nil }
        let network = address & netmask
        return network | 1 == address ? network | 2 : network | 1
    }

    private static func ipv4(_ socketAddress: UnsafeMutablePointer<sockaddr>) -> UInt32 {
        socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
    }
}

/// Resumes the probe's continuation once, with whichever outcome arrives first.
private final class ProbeResult: Sendable {
    private let state = Mutex<(continuation: CheckedContinuation<LocalNetworkAccess, Never>?, early: LocalNetworkAccess?)>((nil, nil))

    func start(_ continuation: CheckedContinuation<LocalNetworkAccess, Never>) {
        state.withLock { state in
            if let early = state.early { continuation.resume(returning: early) } else { state.continuation = continuation }
        }
    }

    func finish(_ access: LocalNetworkAccess) {
        state.withLock { state in
            if let continuation = state.continuation {
                continuation.resume(returning: access)
                state.continuation = nil
                state.early = access
            } else if state.early == nil {
                state.early = access
            }
        }
    }
}
