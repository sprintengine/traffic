import Foundation
import SystemConfiguration

/// The latest news from one machine.
public struct Report: Identifiable, Sendable {
    public var id: String { machine.id }
    public var machine: Machine
    public var traffic: Snapshot?
    public var usage: UsageSnapshot?
    /// Why there is no news, in words for a person.
    public var problem: String?

    public init(machine: Machine) { self.machine = machine }

    /// Things that need attention.
    public var warnings: [String] {
        guard let usage else { return [] }
        var list: [String] = []
        for disk in usage.health?.disks ?? [] where disk.total > 0 && Double(disk.free) / Double(disk.total) < 0.1 {
            list.append(disk.name == "Disk" ? "The disk is almost full" : "\(disk.name) is almost full")
        }
        if usage.health?.lowOnMemory == true { list.append("Short of memory") }
        if usage.health?.hot == true { list.append("Running hot") }
        let minute = usage.everything.history.suffix(60 / UsageEngine.interval)
        if minute.count == 60 / UsageEngine.interval, minute.allSatisfy({ $0.cpu > 0.9 }) { list.append("The processor has been busy for over a minute") }
        return list
    }
}

/// Watches this Mac and every machine on your tailnet that is online.
public final class Fleet: @unchecked Sendable {
    /// The id of the Mac that this runs on.
    public static let here = "this-mac"

    private let reader: URL
    private let extra: [String]
    private let includeLocal = Flag()
    private var onDisk: @Sendable (String, DiskPage) -> Void = { _, _ in }
    private let lock = NSLock()
    private var reports: [String: Report] = [:]
    private var remotes: [String: RemoteMachine] = [:]
    private let engine = Engine(), usage = UsageEngine()
    private let share: Share?
    private let disks = DiskWatch()
    private let asking = DispatchQueue(label: "disks")

    /// `reader` is the `traffic-log` program, which is copied to other Macs.
    /// `extra` names more SSH hosts to watch, beside the tailnet.
    /// `sharing` lets your other machines read this one over Tailscale.
    public init(reader: URL, extra: [String] = [], sharing: Bool = false) {
        self.reader = reader; self.extra = extra; share = sharing ? Share(disks: disks) : nil
    }

    /// `onList` gets every known machine whenever the list changes, and `onReport` gets the news from one of them.
    /// `onDisk` gets the answers to `ask`.
    public func start(onList: @escaping @Sendable ([Machine]) -> Void, onReport: @escaping @Sendable (Report) -> Void,
                      onDisk: @escaping @Sendable (String, DiskPage) -> Void = { _, _ in }) {
        self.onDisk = onDisk
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "This Mac"
        let this = Machine(id: Fleet.here, name: name, destination: "", system: .mac, online: true)
        reports[this.id] = Report(machine: this)
        engine.start(includeLocal: { [includeLocal] in includeLocal.value }) { [weak self] s in
            guard let self else { return }
            update(this.id, onReport) { $0.traffic = s }
            for on in [false, true] where share?.isWanted(includeLocal: on) == true {
                share?.send(Frame(traffic: engine.snapshot(includeLocal: on).newest), includeLocal: on)
            }
        }
        usage.start { [weak self] s in
            guard let self else { return }
            disks.keep(s.health?.disks ?? [])
            update(this.id, onReport) { $0.usage = s }
            if share?.isWanted() == true { share?.send(Frame(usage: s.newest)) }
        }
        share?.start()
        Thread.detachNewThread { [weak self] in
            var last: [Machine] = []
            while let self {
                // This thread never ends, so without a pool the pipes to other programs would stay open.
                let machines = autoreleasepool { [this] + Machine.find(extra: self.extra) }
                connect(machines, onReport)
                if machines != last { onList(machines); last = machines }
                Thread.sleep(forTimeInterval: 30)
            }
        }
    }

    private func connect(_ machines: [Machine], _ onReport: @escaping @Sendable (Report) -> Void) {
        lock.lock(); defer { lock.unlock() }
        let online = machines.filter { $0.online && $0.id != Fleet.here }
        // One whose SSH settings changed starts again with the new ones.
        for (id, remote) in remotes where !online.contains(remote.machine) {
            remote.stop()
            remotes[id] = nil
            reports[id] = nil
        }
        for machine in online where remotes[machine.id] == nil {
            reports[machine.id] = Report(machine: machine)
            let remote = RemoteMachine(machine: machine, reader: reader)
            remotes[machine.id] = remote
            remote.setIncludeLocal(includeLocal.value)
            remote.start { [weak self] news in
                if case .disk(let page) = news { self?.onDisk(machine.id, page); return }
                self?.update(machine.id, onReport) { report in
                    switch news {
                    case .disk: break
                    case .traffic(let s): report.traffic = s; report.problem = nil
                    case .usage(let s): report.usage = s; report.problem = nil
                    case .problem(let text): report.traffic = nil; report.usage = nil; report.problem = text
                    }
                }
            }
        }
    }

    private func update(_ id: String, _ onReport: (Report) -> Void, _ change: (inout Report) -> Void) {
        lock.lock()
        guard var report = reports[id] else { lock.unlock(); return }
        change(&report)
        reports[id] = report
        lock.unlock()
        onReport(report)
    }

    /// Asks a machine what is in a folder. Asking about a drive for the first time starts to measure
    /// it, so ask again to see how far it has come.
    public func ask(_ machine: String, _ request: DiskRequest) {
        asking.async { [self] in
            if machine == Fleet.here {
                if let page = disks.page(request) { onDisk(machine, page) }
            } else {
                lock.withLock { remotes[machine] }?.ask(request)
            }
        }
    }

    public func setIncludeLocal(_ on: Bool) {
        includeLocal.value = on
        lock.withLock { remotes.values.forEach { $0.setIncludeLocal(on) } }
    }

    public func stop() {
        engine.stop()
        share?.stop()
        lock.withLock { remotes.values.forEach { $0.stop() } }
    }
}

/// `traffic-log fleet`: the state of every machine as JSON, for other programs to read.
enum FleetCommand {
    struct Rate: Encodable { let down, up: Int64 }
    struct ProcessOut: Encodable { let name: String, count: Int, cpu_percent, gpu_percent: Double, memory_bytes: Int64 }
    struct AppOut: Encodable {
        let name: String, cpu_percent, gpu_percent: Double, memory_bytes: Int64, network_bytes_per_second: Rate, processes: [ProcessOut]
    }
    struct DiskOut: Encodable { let name: String, free_bytes, total_bytes: Int64 }
    struct MachineOut: Encodable {
        let id, name, system, status: String
        var problem: String?, version: String?, uptime_seconds: Int?
        var cpu_percent, gpu_percent, temperature_celsius, fan_percent, fan_rpm: Double?, memory_used_bytes, memory_total_bytes, swap_used_bytes: Int64?
        var network_bytes_per_second: Rate?, disks: [DiskOut]?, warnings: [String] = [], apps: [AppOut] = []
    }
    struct Out: Encodable { let time: String, machines: [MachineOut] }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var machines: [Machine]?
        var reports: [String: Report] = [:]
        /// Ready once every machine that is online has given two readings, or a reason.
        var ready: Bool {
            lock.withLock {
                guard let machines else { return false }
                return machines.filter(\.online).allSatisfy { m in
                    guard let r = reports[m.id] else { return false }
                    return r.problem != nil || !(r.usage?.everything.history.isEmpty ?? true) && r.traffic != nil
                }
            }
        }
    }

    static func main(_ arguments: [String]) -> Never {
        func fail(_ text: String) -> Never { FileHandle.standardError.write(Data((text + "\n").utf8)); exit(2) }
        var every: Double?, hosts: [String] = [], rest = arguments[...]
        while let option = rest.popFirst() {
            guard let value = rest.popFirst() else { fail(ProcessLog.help) }
            switch option {
            case "--every": every = Double(value) ?? 0
            case "--host" where !value.hasPrefix("-"): hosts.append(value)
            default: fail(ProcessLog.help)
            }
        }
        if let every, !(1...86400).contains(every) { fail("--every needs a number of seconds from 1 to 86400.") }
        guard let program = Bundle.main.executableURL else { fail("This program can't find itself.") }

        let state = State(), fleet = Fleet(reader: program, extra: hosts)
        fleet.start(onList: { list in state.lock.withLock { state.machines = list } },
                    onReport: { r in state.lock.withLock { state.reports[r.id] = r } })
        let deadline = Date().addingTimeInterval(20)
        while !state.ready, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }

        let encoder = JSONEncoder(), dates = ISO8601DateFormatter()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        while true {
            let machines = state.lock.withLock { (state.machines ?? []).map { describe($0, state.reports[$0.id]) } }
            let line = try! encoder.encode(Out(time: dates.string(from: Date()), machines: machines))
            do { try FileHandle.standardOutput.write(contentsOf: line + [10]) } catch { break }
            guard let every else { break }
            Thread.sleep(forTimeInterval: every)
        }
        fleet.stop()
        exit(0)
    }

    static func describe(_ machine: Machine, _ report: Report?) -> MachineOut {
        func percent(_ share: Double) -> Double { (share * 1000).rounded() / 10 }
        var out = MachineOut(id: machine.id, name: machine.name, system: machine.system.rawValue,
                             status: !machine.online ? "offline" : report?.usage != nil ? "ok" : report?.problem != nil ? "problem" : "connecting")
        guard machine.online, let report else { return out }
        out.problem = report.problem
        guard let usage = report.usage else { return out }
        let load = usage.everything.load
        out.version = usage.health?.system
        out.uptime_seconds = usage.health.map { Int($0.uptime) }
        out.cpu_percent = percent(load.cpu)
        out.gpu_percent = machine.system != .linux ? percent(load.gpu) : nil
        out.temperature_celsius = load.temperature.map { ($0 * 10).rounded() / 10 }
        out.fan_percent = load.fan.map(percent)
        if let fan = load.fan, let top = usage.health?.fanTop { out.fan_rpm = (fan * top).rounded() }
        out.memory_used_bytes = load.memory
        out.memory_total_bytes = usage.totalMemory
        out.swap_used_bytes = usage.health?.swapUsed
        out.network_bytes_per_second = report.traffic.map { Rate(down: $0.everything.rate.down, up: $0.everything.rate.up) }
        out.disks = usage.health?.disks.map { DiskOut(name: $0.name, free_bytes: $0.free, total_bytes: $0.total) }
        out.warnings = report.warnings
        let rates = Dictionary(uniqueKeysWithValues: (report.traffic?.apps ?? []).map { ($0.id, $0.rate) })
        out.apps = usage.apps.sorted { ($0.load.cpu, $0.load.memory) > ($1.load.cpu, $1.load.memory) }.map { app in
            AppOut(name: app.id, cpu_percent: percent(app.load.cpu), gpu_percent: percent(app.load.gpu), memory_bytes: app.load.memory,
                   network_bytes_per_second: Rate(down: rates[app.id]?.down ?? 0, up: rates[app.id]?.up ?? 0),
                   processes: app.processes.sorted { $0.load.memory > $1.load.memory }.map {
                       ProcessOut(name: $0.name, count: $0.count, cpu_percent: percent($0.load.cpu), gpu_percent: percent($0.load.gpu), memory_bytes: $0.load.memory)
                   })
        }
        return out
    }
}
