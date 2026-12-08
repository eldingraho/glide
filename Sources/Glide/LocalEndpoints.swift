import Darwin
import Foundation

enum LocalEndpoints {
    struct InterfaceAddress: Equatable {
        let name: String
        let ipv4: [UInt8]
        let flags: UInt32

        var ipv4String: String { LocalEndpoints.ipv4String(ipv4) ?? "" }
    }

    static func ipv4String(_ octets: [UInt8]) -> String? {
        guard octets.count == 4 else { return nil }
        return octets.map(String.init).joined(separator: ".")
    }

    private static let excludedPrefixes = [
        "lo", "utun", "ipsec", "ppp", "awdl", "llw", "gif", "stf", "anpi", "ap", "vmenet"
    ]

    static func isEligible(_ iface: InterfaceAddress) -> Bool {
        guard iface.ipv4.count == 4 else { return false }
        let up = (iface.flags & UInt32(IFF_UP)) != 0
        let running = (iface.flags & UInt32(IFF_RUNNING)) != 0
        let loopback = (iface.flags & UInt32(IFF_LOOPBACK)) != 0
        let p2p = (iface.flags & UInt32(IFF_POINTOPOINT)) != 0
        guard up && running && !loopback && !p2p else { return false }

        let name = iface.name
        if excludedPrefixes.contains(where: { name.hasPrefix($0) }) { return false }
        // Exclude Internet Sharing / VM bridges (bridge100, bridge101, ...); allow bridge0 (Thunderbolt Bridge).
        if name.hasPrefix("bridge"), name != "bridge0" { return false }

        let b0 = iface.ipv4[0]
        let b1 = iface.ipv4[1]
        if b0 == 127 || b0 == 0 { return false }
        // 169.254.0.0/16 link-local is only useful on Thunderbolt Bridge (bridge0).
        if b0 == 169 && b1 == 254 && name != "bridge0" { return false }
        return true
    }

    static func select(
        interfaces: [InterfaceAddress],
        preferredInterfaces: [String] = []
    ) -> InterfaceAddress? {
        let eligible = interfaces.filter(isEligible)
        guard !eligible.isEmpty else { return nil }

        for pref in preferredInterfaces {
            if let match = eligible.first(where: { $0.name == pref }) {
                return match
            }
        }
        if let en = eligible.first(where: { $0.name.hasPrefix("en") }) {
            return en
        }
        if let tb = eligible.first(where: { $0.name == "bridge0" }) {
            return tb
        }
        return eligible.first
    }

    static func selectAll(
        interfaces: [InterfaceAddress],
        preferredInterfaces: [String] = [],
        limit: Int = 4
    ) -> [String] {
        let eligible = interfaces.filter(isEligible)
        var ordered: [InterfaceAddress] = []
        for pref in preferredInterfaces {
            for item in eligible where item.name == pref && !ordered.contains(item) {
                ordered.append(item)
            }
        }
        for item in eligible where item.name.hasPrefix("en") && !ordered.contains(item) {
            ordered.append(item)
        }
        for item in eligible where !ordered.contains(item) {
            ordered.append(item)
        }
        var seen = Set<String>()
        var result: [String] = []
        for item in ordered {
            let s = item.ipv4String
            if seen.insert(s).inserted {
                result.append(s)
                if result.count >= limit { break }
            }
        }
        return result
    }

    static func snapshotInterfaces() -> [InterfaceAddress] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var out: [InterfaceAddress] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let ifa = current.pointee
            if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ifa.ifa_name)
                let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let raw = sin.sin_addr.s_addr // already in network byte order
                let bytes = withUnsafeBytes(of: raw) { Array($0) }
                if bytes.count == 4 {
                    out.append(InterfaceAddress(name: name, ipv4: bytes, flags: ifa.ifa_flags))
                }
            }
            ptr = ifa.ifa_next
        }
        return out
    }

    static func localIPv4Strings() -> Set<String> {
        Set(snapshotInterfaces().map(\.ipv4String))
    }
}
