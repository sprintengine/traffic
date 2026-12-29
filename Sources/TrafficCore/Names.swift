import Foundation

/// Turns addresses into names that a person recognises.
final class Names: @unchecked Sendable {
    private let lock = NSLock()
    private var hosts: [String: String] = [:]
    private var asked: Set<String> = []
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .utility
        return q
    }()

    /// The best name known now. A lookup starts the first time an address is seen.
    func title(for address: String) -> String {
        if address.hasPrefix("224.") || address.hasPrefix("239.") || address.lowercased().hasPrefix("ff") || address.hasSuffix(".255") {
            return "Devices on your network"
        }
        lock.lock(); defer { lock.unlock() }
        if asked.insert(address).inserted {
            queue.addOperation { [self] in
                guard let host = Names.reverseLookup(address) else { return }
                lock.lock(); hosts[address] = host; lock.unlock()
            }
        }
        if let host = hosts[address] { return Names.company(host: host) ?? host }
        return Names.company(address: address) ?? address
    }

    func host(for address: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return hosts[address]
    }

    static func company(host: String) -> String? {
        let known = [
            "1e100.net": "Google", "googleusercontent.com": "Google Cloud", "google.com": "Google",
            "amazonaws.com": "Amazon Web Services", "cloudfront.net": "Amazon CloudFront", "github.com": "GitHub",
            "apple.com": "Apple", "aaplimg.com": "Apple", "akamaitechnologies.com": "Akamai",
            "fbcdn.net": "Meta", "facebook.com": "Meta", "cloudflare.com": "Cloudflare",
            "one.one": "Cloudflare", "dns.google": "Google",
        ]
        return known.first { host == $0.key || host.hasSuffix("." + $0.key) }?.value
    }

    static func company(address: String) -> String? {
        if address.contains(":") {
            let known = ["2606:4700:": "Cloudflare", "2a06:98c1:": "Cloudflare", "2607:6bc0:": "Anthropic",
                         "2a01:b740:": "Apple", "2620:149:": "Apple", "2a00:1450:": "Google", "2607:f8b0:": "Google", "2600:1901:": "Google Cloud",
                         "2a04:4e42:": "Fastly", "2606:50c0:": "GitHub", "2a03:2880:": "Meta"]
            return known.first { address.hasPrefix($0.key) }?.value
        }
        guard let ip = number(address) else { return nil }
        let ranges: [(String, Int, String)] = [
            ("17.0.0.0", 8, "Apple"), ("160.79.104.0", 21, "Anthropic"), ("140.82.112.0", 20, "GitHub"),
            ("185.199.108.0", 22, "GitHub"), ("4.208.26.192", 28, "GitHub"), ("104.16.0.0", 12, "Cloudflare"), ("172.64.0.0", 13, "Cloudflare"),
            ("162.158.0.0", 15, "Cloudflare"), ("188.114.96.0", 20, "Cloudflare"), ("151.101.0.0", 16, "Fastly"),
            ("199.232.0.0", 16, "Fastly"), ("142.250.0.0", 15, "Google"), ("149.154.160.0", 20, "Telegram"),
        ]
        return ranges.first { ip >> (32 - $0.1) == number($0.0)! >> (32 - $0.1) }?.2
    }

    private static func number(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 < 256 }) else { return nil }
        return parts.reduce(0) { $0 << 8 | $1 }
    }

    private static func reverseLookup(_ address: String) -> String? {
        var hints = addrinfo(), info: UnsafeMutablePointer<addrinfo>?
        hints.ai_flags = AI_NUMERICHOST
        guard getaddrinfo(address, nil, &hints, &info) == 0, let info else { return nil }
        defer { freeaddrinfo(info) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NAMEREQD) == 0 else { return nil }
        let name = String(cString: host)
        return name.hasSuffix(".") ? String(name.dropLast()) : name
    }
}
