import Foundation

/// The `traffic-log` command: snapshots of every process, as JSON.
public enum ProcessLog {
    static let help = """
    traffic-log                                 print one snapshot as JSON
    traffic-log --every 30 --file log.jsonl     add a snapshot to a file every 30 seconds
        --max-mb 500                            the most space to use; the older half moves to log.jsonl.1
    traffic-log fleet                           print the state of all your machines as JSON
        --every 5                               keep going, with one line of JSON every 5 seconds
        --host NAME                             also read this SSH host; can be given more than once
    traffic-log disk FOLDER                     print the largest things in a folder or drive as JSON

    In the fleet's output, percentages are shares of the whole machine, from 0 to 100.
    A machine's status is ok, connecting, problem or offline.

    In a snapshot of this Mac:

    footprint_bytes is exact for your own processes. For other users' processes it comes
    from top, which rounds it. cpu_percent is a share of one core, so it can pass 100.
    A value that macOS won't give is null.
    """

    struct Entry: Encodable {
        let pid: Int32, ppid: Int32, name: String, path: String?, started: String
        let footprint_bytes: Int64?, cpu_percent: Double?, threads: Int?

        // Written by hand, because the default leaves out a missing value instead of writing null.
        enum Key: CodingKey { case pid, ppid, name, path, started, footprint_bytes, cpu_percent, threads }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(pid, forKey: .pid); try c.encode(ppid, forKey: .ppid)
            try c.encode(name, forKey: .name); try c.encode(path, forKey: .path)
            try c.encode(started, forKey: .started); try c.encode(footprint_bytes, forKey: .footprint_bytes)
            try c.encode(cpu_percent, forKey: .cpu_percent); try c.encode(threads, forKey: .threads)
        }
    }

    struct Snapshot: Encodable {
        let time: String, memory_used_bytes: Int64?, memory_total_bytes: UInt64
        let memory_pressure: String?, swap_used_bytes: UInt64?, processes: [Entry]

        enum Key: CodingKey { case time, memory_used_bytes, memory_total_bytes, memory_pressure, swap_used_bytes, processes }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(time, forKey: .time); try c.encode(memory_used_bytes, forKey: .memory_used_bytes)
            try c.encode(memory_total_bytes, forKey: .memory_total_bytes); try c.encode(memory_pressure, forKey: .memory_pressure)
            try c.encode(swap_used_bytes, forKey: .swap_used_bytes); try c.encode(processes, forKey: .processes)
        }
    }

    typealias Times = (at: Double, seconds: [Int32: Double])

    public static func main(_ arguments: [String]) {
        var every: Double?, file: String?, cap = 500.0, rest = arguments[...]
        func fail(_ text: String) -> Never { FileHandle.standardError.write(Data((text + "\n").utf8)); exit(2) }
        if arguments.first == "fleet" { FleetCommand.main(Array(arguments.dropFirst())) }
        if arguments.first == "disk" {
            guard arguments.count == 2, !arguments[1].hasPrefix("-") else { fail(help) }
            return DiskCommand.main(arguments[1])
        }
        // Used by the app to read another Mac.
        if arguments.first == "--stream" { Reader.main(temporary: arguments.contains("--temporary")) }
        while let option = rest.popFirst() {
            if option == "--help" || option == "-h" { print(help); return }
            guard let value = rest.popFirst() else { fail(help) }
            switch option {
            case "--every": every = Double(value) ?? 0
            case "--file": file = value
            case "--max-mb": cap = Double(value) ?? 0
            default: fail(help)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var times = readTimes()
        Thread.sleep(forTimeInterval: 1)

        if arguments.isEmpty {
            print(String(decoding: try! encoder.encode(snapshot(since: &times)), as: UTF8.self))
            return
        }
        guard let every, every >= 1, every <= 86400, let file, cap >= 1, cap <= 1_000_000 else { fail(help) }
        while true {
            let start = ProcessInfo.processInfo.systemUptime
            do { try append(encoder.encode(snapshot(since: &times)), to: file, cap: Int(cap * 1_000_000)) }
            catch { FileHandle.standardError.write(Data("Could not write a snapshot: \(error.localizedDescription)\n".utf8)) }
            Thread.sleep(forTimeInterval: max(0.5, every - (ProcessInfo.processInfo.systemUptime - start)))
        }
    }

    static func readTimes() -> Times {
        let text = run("/bin/ps", ["-axo", "pid=,time=,rss="])
        return (ProcessInfo.processInfo.systemUptime, UsageEngine.parse(text).mapValues(\.seconds))
    }

    static func snapshot(since times: inout Times) -> Snapshot {
        let before = times, now = readTimes()
        times = now
        let top = parseTop(run("/usr/bin/top", ["-l", "1", "-stats", "pid,th,mem"]))
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let entries = processTable().map { p -> Entry in
            let pid = p.kp_proc.p_pid
            var buffer = [CChar](repeating: 0, count: 4096)
            let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
            let short = withUnsafeBytes(of: p.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let started = p.kp_proc.p_un.__p_starttime
            var cpu: Double?
            if let a = before.seconds[pid], let b = now.seconds[pid], b >= a, now.at > before.at {
                cpu = ((b - a) / (now.at - before.at) * 1000).rounded() / 10
            }
            return Entry(pid: pid, ppid: p.kp_eproc.e_ppid, name: path.map { ($0 as NSString).lastPathComponent } ?? short, path: path,
                         started: dates.string(from: Date(timeIntervalSince1970: Double(started.tv_sec) + Double(started.tv_usec) / 1e6)),
                         footprint_bytes: UsageEngine.footprint(of: pid) ?? top[pid]?.memory, cpu_percent: cpu, threads: top[pid]?.threads)
        }
        let level: Int32? = value("kern.memorystatus_vm_pressure_level", Int32(0))
        let swap: xsw_usage? = value("vm.swapusage", xsw_usage())
        return Snapshot(time: dates.string(from: Date()), memory_used_bytes: UsageEngine.memoryUsed(),
                        memory_total_bytes: ProcessInfo.processInfo.physicalMemory,
                        memory_pressure: level.map { [1: "normal", 2: "warning", 4: "critical"][$0] ?? "level \($0)" },
                        swap_used_bytes: swap?.xsu_used, processes: entries.sorted { $0.pid < $1.pid })
    }

    static func parseTop(_ text: String) -> [Int32: (threads: Int?, memory: Int64?)] {
        var result: [Int32: (threads: Int?, memory: Int64?)] = [:]
        var inTable = false
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ")
            if f.first == "PID" { inTable = true; continue }
            guard inTable, f.count >= 3, let pid = Int32(f[0]) else { continue }
            // Threads read "all/running", and memory ends in "+" or "-" when it has changed.
            let threads = f[1].split(separator: "/").first.flatMap { Int($0.filter(\.isNumber)) }
            let amount = f[2].filter { !"+-".contains($0) }
            let scale: [Character: Double] = ["B": 1, "K": 1024, "M": 1_048_576, "G": 1_073_741_824]
            let memory = amount.last.flatMap { scale[$0] }.flatMap { s in Double(amount.dropLast()).map { Int64($0 * s) } }
            result[pid] = (threads, memory)
        }
        return result
    }

    /// Adds one line and waits until the drive itself has it, so that a power cut can't lose it.
    static func append(_ line: Data, to path: String, cap: Int) throws {
        func check(_ ok: Bool) throws { if !ok { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) } }
        var fd = open(path, O_RDWR | O_CREAT | O_APPEND, 0o600)
        try check(fd >= 0)
        defer { close(fd) }
        var size = lseek(fd, 0, SEEK_END), data = line + [10]
        if size > 0, Int(size) + data.count + 1 > cap / 2 {
            try check(rename(path, path + ".1") == 0)
            close(fd)
            fd = open(path, O_RDWR | O_CREAT | O_APPEND, 0o600)
            try check(fd >= 0)
            size = 0
        }
        // A power cut can leave half a line behind. Start a new one after it.
        var last: UInt8 = 10
        if size > 0, pread(fd, &last, 1, size - 1) == 1, last != 10 { data = Data("\n".utf8) + data }
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = write(fd, raw.baseAddress! + done, raw.count - done)
                try check(n > 0)
                done += n
            }
        }
        if fcntl(fd, F_FULLFSYNC) != 0 { try check(fsync(fd) == 0) }
    }

    /// Gives up after ten seconds, so that a jammed system can't stop the log.
    private static func run(_ tool: String, _ arguments: [String]) -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let fd = pipe.fileHandleForReading.fileDescriptor, deadline = ProcessInfo.processInfo.systemUptime + 10
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0, poll(&p, 1, Int32(left * 1000)) > 0 else { process.terminate(); return "" }
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func processTable() -> [kinfo_proc] {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
        size += 64 * MemoryLayout<kinfo_proc>.stride
        var table = Array(repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        guard sysctl(&mib, 3, &table, &size, nil, 0) == 0 else { return [] }
        return Array(table.prefix(size / MemoryLayout<kinfo_proc>.stride))
    }

    private static func value<T: BitwiseCopyable>(_ name: String, _ empty: T) -> T? {
        var value = empty, size = MemoryLayout<T>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }
}
