import Foundation

/// What a connection is for. The order is fixed because the colours follow it.
public enum Kind: Int, CaseIterable, Codable, Sendable {
    case web, live, ssh, messages, database, screen, discovery, vpn, other

    public var title: String {
        switch self {
        case .web: "Web"
        case .live: "Live web connections"
        case .ssh: "SSH"
        case .messages: "Mail and push"
        case .database: "Databases"
        case .screen: "Screen sharing"
        case .discovery: "Lookups"
        case .vpn: "VPN tunnel"
        case .other: "Other"
        }
    }

    public var explanation: String {
        switch self {
        case .web: "Pages, downloads and API calls."
        case .live: "These stay open and keep passing data, as WebSockets and streamed replies do. The contents are encrypted, so which one it is can't be seen."
        case .ssh: "Terminals, file copies and Git over SSH."
        case .messages: "Email, and the connection that delivers notifications."
        case .database: "Database clients and servers."
        case .screen: "Remote desktop."
        case .discovery: "Finding names, devices and the time."
        case .vpn: "The encrypted tunnel that carries other apps' traffic."
        case .other: "Traffic on ports with no well-known use."
        }
    }

    static func of(port: Int, proto: String, process: String) -> Kind {
        let name = process.lowercased()
        if name == "ssh" || name.hasPrefix("sshd") || name.hasPrefix("mosh") { return .ssh }
        if name == "mdnsresponder" { return .discovery }
        if name.contains("tailscale") || name.contains("wireguard") || name.contains("openvpn"),
           proto.hasPrefix("udp"), port != 53, port != 5353 { return .vpn }
        if proto.hasPrefix("quic") { return .web }
        switch port {
        case 80, 443, 8080, 8443: return .web
        case 22: return .ssh
        case 25, 110, 143, 465, 587, 993, 995, 5222, 5223, 5228: return .messages
        case 1433, 3306, 5432, 6379, 9200, 27017: return .database
        case 3283, 3389, 5900...5902: return .screen
        case 53, 67, 68, 123, 137, 138, 546, 547, 853, 1900, 3702, 5353, 5355: return .discovery
        case 500, 1194, 4500, 41641, 51820: return .vpn
        default: return .other
        }
    }
}

/// Notices web connections that stay open and keep passing data.
struct LiveDetector {
    private var windows = 0
    private var lastWindow = -1
    private var firstSeen: Int

    init(now: Int) { firstSeen = now }

    mutating func sawTraffic(at second: Int) {
        let window = second / 10
        if window != lastWindow { windows += 1; lastWindow = window }
    }

    /// Open for over a minute, with data in at least four separate ten-second spells.
    func isLive(at second: Int) -> Bool { second - firstSeen >= 60 && windows >= 4 }
}
