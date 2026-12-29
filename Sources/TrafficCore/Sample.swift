import Foundation

public struct Bytes: Equatable, Codable, Sendable {
    public var down: Int64
    public var up: Int64
    public init(down: Int64 = 0, up: Int64 = 0) { self.down = down; self.up = up }
    public var total: Int64 { down + up }

    public static func + (a: Bytes, b: Bytes) -> Bytes { Bytes(down: a.down + b.down, up: a.up + b.up) }
    public static func += (a: inout Bytes, b: Bytes) { a = a + b }

    /// What was added since `old`. A counter that went backwards belongs to something new.
    func since(_ old: Bytes?) -> Bytes {
        guard let old, down >= old.down, up >= old.up else { return self }
        return Bytes(down: down - old.down, up: up - old.up)
    }
}

/// One end of a connection. Wildcards are stored as "*" and port 0.
public struct Endpoint: Hashable, Sendable {
    public let host: String
    public let port: Int

    init(host: String, port: Int) { self.host = host; self.port = port }

    init(_ text: Substring, v6: Bool) {
        let cut = text.lastIndex(of: v6 ? "." : ":") ?? text.endIndex
        var host = String(text[..<cut])
        if let scope = host.firstIndex(of: "%") { host = String(host[..<scope]) }
        self.host = host
        port = cut == text.endIndex ? 0 : Int(text[text.index(after: cut)...]) ?? 0
    }
}

struct Connection {
    let proto: String
    let local: Endpoint
    let remote: Endpoint
    let interface: String
    let state: String
    var bytes: Bytes
}

struct ProcessSample {
    let pid: Int32
    let name: String
    /// Includes connections that have already closed.
    var bytes: Bytes
    var connections: [String: Connection] = [:]
}

/// Turns the CSV that `nettop` prints into samples.
struct Sample {
    var processes: [Int32: ProcessSample] = [:]
    var listeningPorts: [Int: Int32] = [:]

    static let columns = "interface,state,bytes_in,bytes_out"

    static func isHeader(_ line: String) -> Bool { line.hasPrefix(",interface,") }

    init(lines: [String]) {
        var current: Int32?
        for line in lines where !Sample.isHeader(line) {
            // Read from the right, because a process name may contain a comma.
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count >= 6 else { continue }
            let n = f.count
            let bytes = Bytes(down: Int64(f[n - 3]) ?? 0, up: Int64(f[n - 2]) ?? 0)
            let state = String(f[n - 4]), interface = String(f[n - 5])
            let title = f[0...(n - 6)].joined(separator: ",")

            if let arrow = title.range(of: "<->"), let space = title.firstIndex(of: " "),
               ["tcp4", "tcp6", "udp4", "udp6", "quic4", "quic6"].contains(String(title[..<space])) {
                guard let pid = current else { continue }
                let proto = String(title[..<space])
                let v6 = proto.hasSuffix("6")
                let local = Endpoint(title[title.index(after: space)..<arrow.lowerBound], v6: v6)
                let remote = Endpoint(title[arrow.upperBound...], v6: v6)
                if state == "Listen" { listeningPorts[local.port] = pid; continue }
                if bytes.total == 0 && remote.host == "*" { continue }
                let key = title + "|" + interface
                if processes[pid]?.connections[key] != nil {
                    processes[pid]?.connections[key]?.bytes += bytes
                } else {
                    processes[pid]?.connections[key] = Connection(
                        proto: proto, local: local, remote: remote,
                        interface: interface, state: state, bytes: bytes)
                }
            } else if let dot = title.lastIndex(of: "."), let pid = Int32(title[title.index(after: dot)...]) {
                current = pid
                processes[pid] = ProcessSample(pid: pid, name: String(title[..<dot]), bytes: bytes)
            }
        }
    }
}
