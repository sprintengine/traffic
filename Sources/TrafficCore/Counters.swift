import Foundation

/// Makes sense of the raw counters that the Linux and Windows readers send, with the same
/// engines that measure this Mac.
final class CounterReader {
    private struct Line: Decodable {
        struct Proc: Decodable { let pid: Int32, app: String, label: String, seconds: Double, memory: Int64, started: Double, gpu: Double?, args: [String]? }
        struct Socket: Decodable { let pid: Int32, proto: String, local: String, lport: Int, remote: String, rport: Int, down: Int64, up: Int64 }
        let cores: Int, memoryTotal: Int64, memoryUsed: Int64, cpu: Double, gpu: Double?, temperature: Double?, fan: Double?, net: [Int64], health: Health
        let names: [String: [String]], totals: [String: [Int64]], sockets: [Socket], listening: [String: Int32]
        let procs: [Proc]
    }

    private var names: [Int32: [String]] = [:]
    private var roles: [Int32: String] = [:]
    private var started: [Int32: Double] = [:]
    private var network = [Bytes]()
    private var counter: Bytes?
    private var usage: UsageEngine?
    private var time = 0.0
    private lazy var engine = Engine { [unowned self] pid, _ in owner(pid) }

    private func owner(_ pid: Int32) -> Owner {
        let n = names[pid] ?? ["Other", "Other"]
        return Owner(app: n[0], label: n[1], role: roles[pid])
    }

    func read(_ data: Data, includeLocal: Bool) throws -> Frame {
        let line = try JSONDecoder().decode(Line.self, from: data)
        for (pid, n) in line.names { names[Int32(pid)!] = n }
        for p in line.procs {
            names[p.pid] = [p.app, p.label]; started[p.pid] = p.started
            roles[p.pid] = p.args.flatMap { Owners.role(name: "", arguments: $0) }
        }

        var sample = Sample(lines: [])
        for (pid, b) in line.totals {
            sample.processes[Int32(pid)!] = ProcessSample(pid: Int32(pid)!, name: names[Int32(pid)!]?[1] ?? "", bytes: Bytes(down: b[0], up: b[1]))
        }
        for s in line.sockets {
            let vpn = s.local.hasPrefix("fd7a:115c:a1e0:") || Engine.isTailnet(s.local)
            let local = s.remote.hasPrefix("127.") || s.remote == "::1" || s.remote == s.local
            sample.processes[s.pid]?.connections["\(s.proto) \(s.local) \(s.lport) \(s.remote) \(s.rport)"] = Connection(
                proto: s.proto, local: Endpoint(host: s.local, port: s.lport), remote: Endpoint(host: s.remote, port: s.rport),
                interface: local ? "lo" : vpn ? "utun" : "eth", state: "", bytes: Bytes(down: s.down, up: s.up))
        }
        for (port, pid) in line.listening { sample.listeningPorts[Int(port)!] = pid }
        engine.add(sample)

        // Without admin rights the apps don't add up to everything, so the machine's own counters give the total.
        let now = Bytes(down: line.net[0], up: line.net[1])
        if counter != nil { network = Array((network + [now.since(counter)]).suffix(Engine.historyCount)) }
        counter = now
        var traffic = engine.snapshot(includeLocal: includeLocal)
        traffic.everything = traffic.everything.with(history: network)

        time += Double(Engine.interval)
        let usage = self.usage ?? UsageEngine(cores: line.cores, findOwner: { [unowned self] in owner($0) },
                                              findStart: { [unowned self] in started[$0].map(Date.init(timeIntervalSince1970:)) })
        self.usage = usage
        let readings = Dictionary(uniqueKeysWithValues: line.procs.map { ($0.pid, UsageEngine.Reading(seconds: $0.seconds, memory: $0.memory, gpu: $0.gpu ?? 0)) })
        var whole = Load(cpu: line.cpu, gpu: line.gpu ?? 0, memory: line.memoryUsed)
        whole.temperature = line.temperature
        whole.fan = line.fan
        var snapshot = usage.add(readings, whole: whole, at: time)
        snapshot.totalMemory = line.memoryTotal
        snapshot.health = line.health
        let running = Set(readings.keys)
        roles = roles.filter { running.contains($0.key) }
        started = started.filter { running.contains($0.key) }
        names = names.filter { running.contains($0.key) || line.names[String($0.key)] != nil }
        return Frame(traffic: traffic, usage: snapshot)
    }
}
