import Foundation

/// One line that the reader on another Mac sends. Its histories hold only the newest value.
struct Frame: Codable {
    var traffic: Snapshot?
    var usage: UsageSnapshot?
}

/// Puts the newest values back together into histories.
struct HistoryKeeper<Value> {
    private var kept: [String: [Value]] = [:]
    private var length = 0
    let limit: Int, empty: Value
    init(limit: Int, empty: Value) { self.limit = limit; self.empty = empty }

    mutating func add(_ newest: [String: Value]) {
        guard !newest.isEmpty else { return }
        for (id, value) in newest {
            let before = kept[id] ?? Array(repeating: empty, count: length)
            kept[id] = Array((before + [value]).suffix(limit))
        }
        kept = kept.filter { newest[$0.key] != nil }
        length = min(limit, length + 1)
    }

    subscript(id: String) -> [Value] { kept[id] ?? [] }
}

/// The reader's side: `traffic-log --stream`. It runs until its input closes, which
/// happens when the connection drops or the app moves on.
enum Reader {
    static func main(temporary: Bool) -> Never {
        if temporary { removeSelf() }
        let engine = Engine(), usage = UsageEngine()
        let local = Flag(), output = NSLock(), encoder = JSONEncoder()
        @Sendable func send(_ frame: Frame) {
            output.lock(); defer { output.unlock() }
            guard let line = try? encoder.encode(frame) else { return }
            do { try FileHandle.standardOutput.write(contentsOf: line + [10]) } catch { engine.stop(); exit(0) }
        }
        engine.start(includeLocal: { local.value }) { send(Frame(traffic: $0.newest)) }
        usage.start { send(Frame(usage: $0.newest)) }
        while let line = readLine() { local.value = line == "1" }
        engine.stop()
        exit(0)
    }

    /// The copy that was sent here is deleted as soon as it runs, so nothing is left behind.
    private static func removeSelf() {
        guard let program = Bundle.main.executablePath else { return }
        let folder = (program as NSString).deletingLastPathComponent
        guard (folder as NSString).lastPathComponent.hasPrefix("traffic-reader.") else { return }
        try? FileManager.default.removeItem(atPath: folder)
    }
}

public final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    public init() {}
    public var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// A computer that can be watched.
public struct Machine: Identifiable, Hashable, Sendable {
    public enum System: String, Sendable { case mac = "macOS", linux, windows }

    /// Its name on the tailnet.
    public let id: String
    public let name: String
    /// What to give to ssh: a host from your SSH settings when one points here.
    public let destination: String
    public let system: System
    public let online: Bool
    /// For a host that was asked for by name, which may only be known from an included file.
    var usesAllSettings = false

    /// Your computers on the tailnet, and any `extra` SSH hosts.
    static func find(extra: [String]) -> [Machine] {
        let others = extra.compactMap { host -> Machine? in
            // Only asked for by name, so it's fine to connect to find out what it runs.
            guard let kind = output("/usr/bin/ssh", ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "RemoteCommand=none", "--", host, "uname -s"]) else {
                return Machine(id: host, name: host, destination: host, system: .linux, online: false, usesAllSettings: true)
            }
            return Machine(id: host, name: host, destination: host, system: String(decoding: kind, as: UTF8.self).contains("Darwin") ? .mac : .linux, online: true, usesAllSettings: true)
        }
        let tools = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"]
        guard let tool = tools.first(where: FileManager.default.isExecutableFile),
              let status = output(tool, ["status", "--json"]) else { return others }
        return parse(status, hosts: configuredHosts) + others
    }

    static func parse(_ status: Data, hosts: [String: String]) -> [Machine] {
        guard let json = try? JSONSerialization.jsonObject(with: status) as? [String: Any],
              let peers = json["Peer"] as? [String: [String: Any]] else { return [] }
        return peers.values.compactMap { peer in
            guard let system = System(rawValue: peer["OS"] as? String ?? ""), let dns = peer["DNSName"] as? String, !dns.isEmpty else { return nil }
            let id = dns.hasSuffix(".") ? String(dns.dropLast()) : dns
            let addresses = [id] + (peer["TailscaleIPs"] as? [String] ?? [])
            return Machine(id: id, name: peer["HostName"] as? String ?? id, destination: addresses.lazy.compactMap { hosts[$0] }.first ?? id,
                           system: system, online: peer["Online"] as? Bool == true)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    /// A copy of your SSH settings without the other files that they include. Those can be on
    /// an external drive, even through a link, and when an app's ssh opens a file there,
    /// macOS stops it and shows a permission pop-up.
    static let sshSettings: String = {
        let text = (try? String(contentsOfFile: NSHomeDirectory() + "/.ssh/config", encoding: .utf8)) ?? ""
        let path = NSTemporaryDirectory() + "traffic-ssh-settings"
        try? Data(withoutIncludes(text).utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        chmod(path, 0o600)
        return path
    }()

    static func withoutIncludes(_ settings: String) -> String {
        settings.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let words = line.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "=" })
            return words.first != "include"
        }.joined(separator: "\n")
    }

    /// Your SSH settings, by the address that each host leads to. They can hold a user name or a key.
    private static let configuredHosts: [String: String] = {
        guard let text = try? String(contentsOfFile: sshSettings, encoding: .utf8) else { return [:] }
        var hosts: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.first?.lowercased() == "host" else { continue }
            for alias in words.dropFirst() where !alias.hasPrefix("-") && !alias.contains(where: "*?!".contains) {
                guard let settings = output("/usr/bin/ssh", ["-F", sshSettings, "-G", alias]) else { continue }
                for setting in String(decoding: settings, as: UTF8.self).split(separator: "\n") where setting.hasPrefix("hostname ") {
                    let host = String(setting.dropFirst(9))
                    if hosts[host] == nil { hosts[host] = alias }
                }
            }
        }
        return hosts
    }()

    private static func output(_ tool: String, _ arguments: [String]) -> Data? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}

/// Reads another machine over ssh. It copies a small reader there, which deletes itself once it runs.
final class RemoteMachine: @unchecked Sendable {
    enum Update: Sendable { case traffic(Snapshot), usage(UsageSnapshot), problem(String) }

    private let machine: Machine
    private let reader: URL
    private let lock = NSLock()
    private var stopped = false
    private var process: Process?
    private var input: FileHandle?
    private var includeLocal = false

    init(machine: Machine, reader: URL) { self.machine = machine; self.reader = reader }

    func start(_ onUpdate: @escaping @Sendable (Update) -> Void) {
        Thread.detachNewThread { [self] in
            while !lock.withLock({ stopped }) {
                let problem = session(onUpdate)
                if lock.withLock({ stopped }) { return }
                onUpdate(.problem(problem))
                for _ in 0..<30 where !lock.withLock({ stopped }) { Thread.sleep(forTimeInterval: 0.5) }
            }
        }
    }

    func stop() {
        lock.withLock { stopped = true; process?.terminate() }
    }

    func setIncludeLocal(_ on: Bool) {
        lock.withLock { includeLocal = on; tell() }
    }

    private func tell() { try? input?.write(contentsOf: Data((includeLocal ? "1\n" : "0\n").utf8)) }

    /// BatchMode makes ssh fail instead of asking for a password, so it can never show a prompt.
    private func ssh(_ command: String) -> (process: Process, errors: Pipe) {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let options = ["BatchMode=yes", "ConnectTimeout=10", "ServerAliveInterval=10", "ServerAliveCountMax=3", "Compression=yes",
                       "RemoteCommand=none", "ControlMaster=no", "ControlPath=none", "ClearAllForwardings=yes", "LogLevel=ERROR"]
        process.arguments = (machine.usesAllSettings ? [] : ["-F", Machine.sshSettings]) + ["-T"] + options.flatMap { ["-o", $0] } + ["--", machine.destination, command]
        process.standardError = errors
        return (process, errors)
    }

    private func launch(_ process: Process) -> Bool {
        lock.withLock {
            guard !stopped, (try? process.run()) != nil else { return false }
            self.process = process
            return true
        }
    }

    private func session(_ onUpdate: (Update) -> Void) -> String {
        if machine.system == .windows {
            // The script travels through the connection, so nothing is saved on the PC.
            return stream(ssh(WindowsReader.command), first: Data((WindowsReader.script + "\n#END\n").utf8), onUpdate)
        }
        // First copy the reader.
        let upload = ssh(#"/bin/sh -c 'd=$(mktemp -d "${TMPDIR:-/tmp}/traffic-reader.XXXXXX") && cat > "$d/traffic-reader" && chmod 700 "$d/traffic-reader" && echo "$d/traffic-reader"'"#)
        let answer = Pipe()
        let program: Data?
        switch machine.system {
        case .mac: program = try? Data(contentsOf: reader)
        case .linux: program = Data(LinuxReader.script.utf8)
        case .windows: program = nil
        }
        guard let program else { return "The reader is missing from the app. Build Traffic again." }
        let sending = Pipe()
        _ = fcntl(sending.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        upload.process.standardInput = sending
        upload.process.standardOutput = answer
        guard launch(upload.process) else { return "ssh couldn't be started." }
        try? sending.fileHandleForWriting.write(contentsOf: program)
        try? sending.fileHandleForWriting.close()
        let path = String(decoding: answer.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let uploadErrors = String(decoding: upload.errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        upload.process.waitUntilExit()
        guard upload.process.terminationStatus == 0, path.hasPrefix("/"), !path.contains("'") else { return RemoteMachine.explain(uploadErrors, name: machine.name) }

        // Then run it.
        return stream(ssh(machine.system == .linux ? "exec python3 '\(path)'" : "exec '\(path)' --stream --temporary"), first: nil, onUpdate)
    }

    /// Reads what a reader sends until the connection ends, and says why it ended.
    private func stream(_ run: (process: Process, errors: Pipe), first: Data?, _ onUpdate: (Update) -> Void) -> String {
        let input = Pipe(), output = Pipe()
        run.process.standardInput = input
        run.process.standardOutput = output
        // Without this, writing to a connection that has just dropped would end the whole app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard launch(run.process) else { return "ssh couldn't be started." }
        if let first { try? input.fileHandleForWriting.write(contentsOf: first) }
        lock.withLock { self.input = input.fileHandleForWriting; tell() }
        defer { lock.withLock { self.input = nil } }

        let decoder = JSONDecoder(), counters = CounterReader()
        var traffic = HistoryKeeper(limit: Engine.historyCount, empty: Bytes())
        var usage = HistoryKeeper(limit: UsageEngine.historyCount, empty: Load())
        var pending = Data(), told = Date()
        while case let data = output.fileHandleForReading.availableData, !data.isEmpty {
            // Shows the reader that someone is still listening.
            if Date().timeIntervalSince(told) >= 10 { told = Date(); lock.withLock { tell() } }
            autoreleasepool {
                pending.append(data)
                while let end = pending.firstIndex(of: 10) {
                    let line = pending[pending.startIndex..<end]
                    if machine.system != .mac {
                        if let frame = try? counters.read(Data(line), includeLocal: lock.withLock { includeLocal }) {
                            if let t = frame.traffic { onUpdate(.traffic(t)) }
                            if let u = frame.usage { onUpdate(.usage(u)) }
                        }
                    } else if let frame = try? decoder.decode(Frame.self, from: line) {
                        if let t = frame.traffic { onUpdate(.traffic(t.restored(&traffic))) }
                        if let u = frame.usage { onUpdate(.usage(u.restored(&usage))) }
                    }
                    pending = Data(pending[(end + 1)...])
                }
            }
        }
        let errors = String(decoding: run.errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        run.process.waitUntilExit()
        return RemoteMachine.explain(errors, name: machine.name)
    }

    static func explain(_ error: String, name: String) -> String {
        if error.contains("Permission denied") { return "\(name) didn't accept your SSH key. Set up a login that works without a password, and Traffic will connect." }
        if error.contains("Host key verification failed") || error.contains("host key is known") {
            return "This Mac doesn't trust \(name) yet. Connect to it once with ssh in Terminal, and Traffic will connect after that."
        }
        if error.contains("refused") { return "\(name) isn't accepting SSH. Turn on Remote Login in its Sharing settings." }
        if error.contains("timed out") || error.contains("Could not resolve") || error.contains("No route") { return "\(name) can't be reached. It may be asleep." }
        if error.contains("python3") && error.contains("not found") { return "\(name) needs python3 installed before Traffic can read it." }
        let last = error.split(separator: "\n").last.map(String.init) ?? ""
        return "The connection to \(name) ended. \(last)".trimmingCharacters(in: .whitespaces)
    }
}
