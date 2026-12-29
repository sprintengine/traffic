import Foundation

/// A line in the detail view: one process talking to one place.
public struct Row: Identifiable, Codable, Sendable {
    public var id: String { "\(app)|\(process)|\(kind.rawValue)|\(remote)|\(port)|\(viaVPN)" }
    public let app: String
    public let process: String
    public let kind: Kind
    public let remote: String
    /// Set only when the port says something that the kind doesn't.
    public let port: Int
    public let viaVPN: Bool
    public var addresses: Set<String> = []
    public var open = 0
    public var bytes = Bytes()
    public var rate = Bytes()
}

public struct AppTraffic: Identifiable, Codable, Sendable {
    public let id: String
    public let name: String
    public let bundlePath: String?
    public let bytes: Bytes
    public let rate: Bytes
    public internal(set) var history: [Bytes]
    public let rows: [Row]

    /// The same traffic, with a history that was measured another way.
    func with(history: [Bytes]) -> AppTraffic {
        AppTraffic(id: id, name: name, bundlePath: bundlePath, bytes: bytes, rate: Engine.rate(history.suffix(Engine.rateCount)), history: history, rows: rows)
    }

    public var kinds: [(kind: Kind, bytes: Bytes, rate: Bytes)] {
        Dictionary(grouping: rows, by: \.kind)
            .map { ($0.key, $0.value.reduce(Bytes()) { $0 + $1.bytes }, $0.value.reduce(Bytes()) { $0 + $1.rate }) }
            .sorted { $0.0.rawValue < $1.0.rawValue }
    }
}

public struct Snapshot: Codable, Sendable {
    /// Traffic through a VPN is counted once here, as the tunnel that carried it.
    public internal(set) var everything: AppTraffic
    public internal(set) var apps: [AppTraffic]

    private var all: [AppTraffic] { [everything] + apps }

    /// A copy that is small enough to send every second.
    var newest: Snapshot {
        var copy = self
        copy.everything.history = everything.history.suffix(1)
        for i in apps.indices { copy.apps[i].history = apps[i].history.suffix(1) }
        return copy
    }

    func restored(_ keeper: inout HistoryKeeper<Bytes>) -> Snapshot {
        keeper.add(Dictionary(uniqueKeysWithValues: all.compactMap { a in a.history.last.map { (a.id, $0) } }))
        var copy = self
        copy.everything.history = keeper[""]
        for i in apps.indices { copy.apps[i].history = keeper[apps[i].id] }
        return copy
    }
}

/// Adds up samples into totals for each app.
public final class Engine: @unchecked Sendable {
    public static let historySeconds = 300
    /// Seconds between samples. Reading less often is the biggest saving there is, and it
    /// loses nothing, because the system's counters keep running in between.
    public static let interval = 2
    static let historyCount = historySeconds / interval
    /// How many samples a rate is averaged over.
    static let rateCount = 3

    static func rate(_ samples: some Collection<Bytes>) -> Bytes {
        let sum = samples.reduce(Bytes(), +), seconds = Int64(max(1, samples.count) * interval)
        return Bytes(down: sum.down / seconds, up: sum.up / seconds)
    }

    /// Where traffic goes. `local` never leaves this Mac.
    enum Route: Hashable { case wire, vpn, local }

    struct Bucket: Hashable {
        let process: String, kind: Kind, address: String, port: Int, route: Route
    }

    private struct Live {
        var bucket: Bucket
        var counter: Bytes
        var total = Bytes()
        var recent = Recent(size: Engine.rateCount)
        var detector: LiveDetector
    }

    private struct Proc {
        let name: String
        let owner: Owner
        var counter = Bytes()
        var connections: [String: Live] = [:]
    }

    private struct App {
        let name: String
        let bundlePath: String?
        var history: [Route: Recent] = [:]
        var ended: [Bucket: Bytes] = [:]
    }

    struct Recent {
        private(set) var values: [Bytes]
        private var next = 0
        init(size: Int) { values = Array(repeating: Bytes(), count: size) }
        mutating func push(_ b: Bytes) { values[next] = b; next = (next + 1) % values.count }
        var ordered: [Bytes] { Array(values[next...] + values[..<next]) }
        var average: Bytes {
            Engine.rate(values)
        }
    }

    private static let unknown = "?"

    private var procs: [Int32: Proc] = [:]
    private var apps: [String: App] = [:]
    private var second = 0
    private var started = false
    private var peers: [Int: String] = [:]
    private let names = Names()
    private let nettop = Nettop()
    private let findOwner: (Int32, String) -> Owner

    public convenience init() { self.init(findOwner: Owners.find) }
    init(findOwner: @escaping (Int32, String) -> Owner) { self.findOwner = findOwner }

    /// Starts sampling on a background thread.
    /// `includeLocal` says whether to show traffic that never leaves this Mac.
    public func start(includeLocal: @escaping @Sendable () -> Bool, onUpdate: @escaping @Sendable (Snapshot) -> Void) {
        Thread.detachNewThread { [self] in
            while true {
                nettop.run { sample in
                    add(sample)
                    onUpdate(snapshot(includeLocal: includeLocal()))
                }
                // nettop stopped, so its counters start again from a new baseline.
                started = false
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    public func stop() { nettop.stop() }

    /// Tailscale gives out addresses from 100.64.0.0 to 100.127.255.255.
    static func isTailnet(_ address: String) -> Bool {
        let p = address.split(separator: ".").compactMap { Int($0) }
        return p.count == 4 && p[0] == 100 && (64...127).contains(p[1])
    }

    static func route(_ c: Connection) -> Route {
        if c.interface.hasPrefix("lo") || c.remote.host == "127.0.0.1" || c.remote.host == "::1" { return .local }
        if c.interface.hasPrefix("utun") || c.interface.hasPrefix("ipsec") { return .vpn }
        return .wire
    }

    func add(_ sample: Sample) {
        second += Engine.interval
        var moved: [String: [Route: Bytes]] = [:]
        for (pid, p) in sample.processes where procs[pid]?.name != p.name {
            if let old = procs[pid] { retire(old) }
            let owner = findOwner(pid, p.name)
            procs[pid] = Proc(name: p.name, owner: owner)
            if apps[owner.app] == nil { apps[owner.app] = App(name: owner.app, bundlePath: owner.bundlePath) }
        }
        updatePeers(sample)

        for (pid, p) in sample.processes {
            var proc = procs[pid]!
            let app = proc.owner.app

            let procMoved = started ? p.bytes.since(proc.counter) : Bytes()
            proc.counter = p.bytes
            var explained = Bytes()

            for (key, c) in p.connections {
                let route = Engine.route(c)
                let inbound = sample.listeningPorts[c.local.port] != nil
                let port = inbound || c.remote.port == 0 ? c.local.port : c.remote.port
                var live = proc.connections[key] ?? Live(
                    bucket: Bucket(process: proc.owner.label, kind: Kind.of(port: port, proto: c.proto, process: p.name),
                                   address: route == .local ? peers[c.remote.port] ?? "" : c.remote.host,
                                   port: port, route: route),
                    counter: Bytes(), detector: LiveDetector(now: second))
                let delta = started ? c.bytes.since(live.counter) : Bytes()
                live.counter = c.bytes
                live.total += delta
                live.recent.push(delta)
                if delta.total > 0 { live.detector.sawTraffic(at: second) }
                if live.bucket.kind == .web, c.proto.hasPrefix("tcp"), live.detector.isLive(at: second) {
                    let b = live.bucket
                    live.bucket = Bucket(process: b.process, kind: .live, address: b.address, port: b.port, route: b.route)
                }
                proc.connections[key] = live
                explained += delta
                moved[app, default: [:]][route, default: Bytes()] += delta
            }

            let gone = proc.connections.filter { p.connections[$0.key] == nil }
            for (key, live) in gone {
                retire(live, app: app)
                proc.connections[key] = nil
            }

            // The process total also covers bytes from connections that closed between samples.
            let rest = Bytes(down: max(0, procMoved.down - explained.down), up: max(0, procMoved.up - explained.up))
            if rest.total > 0 {
                let from = gone.values.max { $0.total.total < $1.total.total }?.bucket
                let routes = Set(proc.connections.values.map(\.bucket.route))
                let bucket = from ?? Bucket(
                    process: proc.owner.label, kind: Kind.of(port: 0, proto: "", process: p.name),
                    address: Engine.unknown, port: 0, route: routes == [.local] ? .local : .wire)
                apps[app]!.ended[bucket, default: Bytes()] += rest
                moved[app, default: [:]][bucket.route, default: Bytes()] += rest
            }
            procs[pid] = proc
        }

        for (pid, proc) in procs where sample.processes[pid] == nil {
            retire(proc)
            procs[pid] = nil
        }
        for id in apps.keys {
            for route in [Route.wire, .vpn, .local] {
                apps[id]!.history[route, default: Recent(size: Engine.historyCount)].push(moved[id]?[route] ?? Bytes())
            }
        }
        started = true
    }

    private func retire(_ proc: Proc) {
        for live in proc.connections.values { retire(live, app: proc.owner.app) }
    }

    private func retire(_ live: Live, app: String) {
        guard live.total.total > 0 else { return }
        apps[app]!.ended[live.bucket, default: Bytes()] += live.total
    }

    /// Remembers which app holds each local port, to name the far end of a local connection.
    private func updatePeers(_ sample: Sample) {
        peers = sample.listeningPorts.compactMapValues { procs[$0]?.owner.label }
        for (pid, p) in sample.processes {
            guard let label = procs[pid]?.owner.label else { continue }
            for c in p.connections.values where Engine.route(c) == .local { peers[c.local.port] = label }
        }
    }

    func snapshot(includeLocal: Bool) -> Snapshot {
        var rows: [String: [String: Row]] = [:]
        func put(_ app: String, _ b: Bucket, _ bytes: Bytes, _ rate: Bytes, open: Bool) {
            if b.route == .local && !includeLocal { return }
            let remote: String
            if b.address == Engine.unknown { remote = "Brief connections" }
            else if b.route == .local { remote = b.address.isEmpty ? "This Mac" : "\(b.address) on this Mac" }
            else if b.address == "*" {
                // One UDP socket can talk to many places, and macOS doesn't say which.
                remote = b.kind == .discovery ? "Devices nearby" : b.kind == .vpn ? "Devices on your VPN" : "Several places"
            } else { remote = names.title(for: b.address) }
            var row = Row(app: app, process: b.process, kind: b.kind, remote: remote,
                          port: b.kind == .other ? b.port : 0, viaVPN: b.route == .vpn)
            row = rows[app]?[row.id] ?? row
            row.bytes += bytes
            row.rate += rate
            if open { row.open += 1 }
            if b.route != .local, b.address != Engine.unknown, b.address != "*" { row.addresses.insert(names.host(for: b.address) ?? b.address) }
            rows[app, default: [:]][row.id] = row
        }
        for (id, app) in apps { for (b, bytes) in app.ended { put(id, b, bytes, Bytes(), open: false) } }
        for proc in procs.values {
            for live in proc.connections.values where live.total.total > 0 {
                put(proc.owner.app, live.bucket, live.total, live.recent.average, open: true)
            }
        }

        func build(_ id: String, _ name: String, _ path: String?, _ rows: [Row], _ history: [Bytes]) -> AppTraffic {
            return AppTraffic(id: id, name: name, bundlePath: path, bytes: rows.reduce(Bytes()) { $0 + $1.bytes },
                              rate: Engine.rate(history.suffix(Engine.rateCount)), history: history,
                              rows: rows.sorted { ($0.bytes.total, $1.id) > ($1.bytes.total, $0.id) })
        }
        // Only the time that was measured, so that a chart doesn't show zeros for the time before.
        let measured = min(max(1, second / Engine.interval - 1), Engine.historyCount)
        func history(_ app: App, _ routes: [Route]) -> [Bytes] {
            var sum = Array(repeating: Bytes(), count: Engine.historyCount)
            for route in routes { if let r = app.history[route]?.ordered { for i in r.indices { sum[i] += r[i] } } }
            return Array(sum.suffix(measured))
        }
        let shown: [Route] = includeLocal ? [.wire, .vpn, .local] : [.wire, .vpn]
        let list = apps.compactMap { id, app -> AppTraffic? in
            guard let r = rows[id], !r.isEmpty else { return nil }
            return build(id, app.name, app.bundlePath, Array(r.values), history(app, shown))
        }
        var all = Array(repeating: Bytes(), count: measured)
        for app in apps.values {
            let h = history(app, shown.filter { $0 != .vpn })
            for i in h.indices { all[i] += h[i] }
        }
        let everything = build("", "Everything", nil, rows.values.flatMap(\.values).filter { !$0.viaVPN }, all)
        return Snapshot(everything: everything, apps: list)
    }
}
