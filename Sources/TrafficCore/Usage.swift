import Foundation

public struct Load: Equatable, Codable, Sendable {
    /// The share of the whole Mac's processor, from 0 to 1.
    public var cpu = 0.0
    /// The share of the GPU's time, from 0 to 1.
    public var gpu = 0.0
    public var memory: Int64 = 0
    /// Only for a whole machine, in degrees Celsius: the chip of a Mac, or the graphics card of a PC.
    public var temperature: Double?
    /// Only for a whole machine: how fast its fan turns, as a share of its top speed.
    public var fan: Double?
    public init(cpu: Double = 0, gpu: Double = 0, memory: Int64 = 0) { self.cpu = cpu; self.gpu = gpu; self.memory = memory }
    static func += (a: inout Load, b: Load) { a.cpu += b.cpu; a.gpu += b.gpu; a.memory += b.memory }
}

/// One running process. For a browser-style app this is often one window or tab.
public struct Member: Identifiable, Codable, Sendable {
    public var id: Int32 { pid }
    public let pid: Int32
    public let started: Date?
    public let load: Load
    public let work: [Work]
}

/// The processes in an app that do the same job.
public struct ProcessLoad: Identifiable, Codable, Sendable {
    public var id: String { name }
    public let name: String
    public var count = 0
    public var load = Load()
    /// Left empty when there is nothing to add to the group's own numbers.
    public var members: [Member] = []
}

public struct AppUsage: Identifiable, Codable, Sendable {
    public let id: String
    public let bundlePath: String?
    public let load: Load
    public internal(set) var history: [Load]
    public let processes: [ProcessLoad]
}

public struct UsageSnapshot: Codable, Sendable {
    public internal(set) var totalMemory: Int64
    public internal(set) var health: Health?
    /// Measured for the Mac itself, so it includes the kernel and shared memory.
    public internal(set) var everything: AppUsage
    public internal(set) var apps: [AppUsage]

    /// A copy that is small enough to send every two seconds.
    var newest: UsageSnapshot {
        var copy = self
        copy.everything.history = everything.history.suffix(1)
        for i in apps.indices { copy.apps[i].history = apps[i].history.suffix(1) }
        return copy
    }

    func restored(_ keeper: inout HistoryKeeper<Load>) -> UsageSnapshot {
        keeper.add(Dictionary(uniqueKeysWithValues: ([everything] + apps).compactMap { a in a.history.last.map { (a.id, $0) } }))
        var copy = self
        copy.everything.history = keeper[""]
        for i in apps.indices { copy.apps[i].history = keeper[apps[i].id] }
        return copy
    }
}

/// Adds up processor, GPU and memory use for each app.
public final class UsageEngine: @unchecked Sendable {
    public static let interval = Engine.interval
    static let historyCount = Engine.historySeconds / interval

    struct Reading { var seconds: Double, memory: Int64, gpu = 0.0 }

    private var owners: [Int32: Owner] = [:]
    private var started: [Int32: Date] = [:]
    private var last: [Int32: Reading] = [:]
    private var lastTime: Double?
    private var history: [String: [Load]] = [:]
    private var bundles: [String: String] = [:]
    private var everything = [Load]()
    private var ticks: (busy: Double, all: Double)?
    private let cores: Double
    private let findOwner: (Int32) -> Owner
    private let findStart: (Int32) -> Date?
    private let findWork: (Int32, Double) -> [Work]

    public convenience init() {
        self.init(cores: ProcessInfo.processInfo.activeProcessorCount, findOwner: { Owners.find(pid: $0, name: "") }, findStart: Threads.started, findWork: Threads.work)
    }
    init(cores: Int, findOwner: @escaping (Int32) -> Owner, findStart: @escaping (Int32) -> Date? = { _ in nil },
         findWork: @escaping (Int32, Double) -> [Work] = { _, _ in [] }) {
        self.findStart = findStart
        self.cores = Double(cores)
        self.findOwner = findOwner
        self.findWork = findWork
    }

    public func start(onUpdate: @escaping @Sendable (UsageSnapshot) -> Void) {
        Thread.detachNewThread { [self] in
            let sensors = Sensors()
            while true {
                autoreleasepool {
                    var readings = UsageEngine.readAll()
                    let gpu = GPU.read()
                    for (pid, seconds) in gpu.seconds { readings[pid]?.gpu = seconds }
                    if !readings.isEmpty {
                        var whole = wholeMac()
                        whole.gpu = gpu.whole
                        whole.temperature = sensors.temperature()
                        let fan = sensors.fan()
                        whole.fan = fan?.share
                        var snapshot = add(readings, whole: whole, at: ProcessInfo.processInfo.systemUptime)
                        snapshot.health = Health.ofThisMac()
                        snapshot.health?.fanTop = fan?.top
                        onUpdate(snapshot)
                    }
                }
                Thread.sleep(forTimeInterval: Double(UsageEngine.interval))
            }
        }
    }

    func add(_ readings: [Int32: Reading], whole: Load, at time: Double) -> UsageSnapshot {
        let elapsed = lastTime.map { time - $0 } ?? 0
        var apps: [String: [String: ProcessLoad]] = [:]
        for (pid, r) in readings {
            // Processor time that went backwards means the process id was reused.
            if let before = last[pid], r.seconds < before.seconds { owners[pid] = nil; last[pid] = nil; started[pid] = nil }
            let owner = owners[pid] ?? findOwner(pid)
            owners[pid] = owner
            // Finished processes that are waiting to be cleaned up have no name.
            if owner.app.isEmpty { continue }
            if let path = owner.bundlePath { bundles[owner.app] = path }
            let before = last[pid] ?? r
            // GPU counters drop when a process closes a window, so a drop counts as nothing.
            let load = elapsed > 0 ? Load(cpu: (r.seconds - before.seconds) / elapsed / cores,
                                          gpu: min(1, max(0, r.gpu - before.gpu) / elapsed), memory: r.memory) : Load(memory: r.memory)
            if started[pid] == nil { started[pid] = findStart(pid) }
            let group = owner.role ?? owner.label
            var p = apps[owner.app]?[group] ?? ProcessLoad(name: group)
            p.count += 1
            p.load += load
            p.members.append(Member(pid: pid, started: started[pid], load: load, work: load.cpu >= 0.001 ? findWork(pid, load.cpu) : []))
            apps[owner.app, default: [:]][group] = p
        }
        owners = owners.filter { readings[$0.key] != nil }
        started = started.filter { readings[$0.key] != nil }
        last = readings
        lastTime = time

        // The first reading has nothing to compare with, so it has no processor share yet.
        let first = elapsed == 0
        func push(_ load: Load, _ h: inout [Load]) {
            if !first { h = Array((h + [load]).suffix(UsageEngine.historyCount)) }
        }
        push(whole, &everything)
        history = history.filter { apps[$0.key] != nil }
        let list = apps.map { id, processes in
            var load = Load()
            for p in processes.values { load += p.load }
            push(load, &history[id, default: Array(repeating: Load(), count: max(0, everything.count - 1))])
            return AppUsage(id: id, bundlePath: bundles[id], load: load, history: history[id]!,
                            processes: processes.values.map { p in
                                var p = p
                                p.members.sort { ($0.started ?? .distantPast, $0.pid) < ($1.started ?? .distantPast, $1.pid) }
                                if p.count == 1, p.members[0].work.isEmpty { p.members = [] }
                                return p
                            })
        }
        return UsageSnapshot(totalMemory: Int64(ProcessInfo.processInfo.physicalMemory), everything: AppUsage(id: "", bundlePath: nil, load: whole, history: everything, processes: []), apps: list)
    }

    /// `ps` can see every process. For your own processes macOS also gives the
    /// memory figure that Activity Monitor shows, so that one is used when it can be read.
    private static func readAll() -> [Int32: Reading] {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,time=,rss="]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [:] }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        var readings = parse(text)
        readings[process.processIdentifier] = nil
        for pid in readings.keys {
            if let bytes = footprint(of: pid) { readings[pid]!.memory = bytes }
        }
        return readings
    }

    /// Only your own processes can be read this way.
    static func footprint(of pid: Int32) -> Int64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? Int64(info.ri_phys_footprint) : nil
    }

    static func parse(_ text: String) -> [Int32: Reading] {
        var readings: [Int32: Reading] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ")
            guard f.count == 3, let pid = Int32(f[0]), let kilobytes = Int64(f[2]) else { continue }
            let day = f[1].split(separator: "-")
            let clock = day.last!.split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            let days = day.count == 2 ? Double(day[0]) ?? 0 : 0
            readings[pid] = Reading(seconds: days * 86400 + clock, memory: kilobytes * 1024)
        }
        return readings
    }

    private func wholeMac() -> Load {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var load = Load()

        var cpu = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let gotCPU = withUnsafeMutablePointer(to: &cpu) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        if gotCPU == KERN_SUCCESS {
            let t = cpu.cpu_ticks, busy = Double(t.0) + Double(t.1) + Double(t.3), all = busy + Double(t.2)
            if let ticks, all > ticks.all { load.cpu = min(1, max(0, (busy - ticks.busy) / (all - ticks.all))) }
            ticks = (busy, all)
        }

        load.memory = UsageEngine.memoryUsed() ?? 0
        return load
    }

    static func memoryUsed() -> Int64? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var memory: Int64?
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let gotMemory = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        if gotMemory == KERN_SUCCESS {
            // App memory, wired and compressed. Cached files are left out, because macOS frees them on demand.
            let pages = Int64(vm.internal_page_count) - Int64(vm.purgeable_count) + Int64(vm.wire_count) + Int64(vm.compressor_page_count)
            memory = pages * Int64(sysconf(_SC_PAGESIZE))
        }
        return memory
    }
}
