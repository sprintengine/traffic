import Foundation

/// The Tailscale program, which knows the machines on your network and who owns each one.
enum Tailscale {
    /// Looked up each time, because it can be installed while the app is open.
    static var tool: String? {
        ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"]
            .first(where: FileManager.default.isExecutableFile)
    }

    static func json(_ arguments: String...) -> [String: Any]? {
        guard let tool, let data = Machine.output(tool, arguments) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Whether the machine with this address is signed in to the same account as this one.
    /// Someone else's machine that is shared with you, or a tagged server, isn't.
    static func isMine(_ address: String) -> Bool {
        guard let status = json("status", "--json"), let who = json("whois", "--json", address) else { return false }
        return sameOwner(status: status, who: who)
    }

    static func sameOwner(status: [String: Any], who: [String: Any]) -> Bool {
        guard let me = (status["Self"] as? [String: Any])?["UserID"] as? Int, me != 0, let node = who["Node"] as? [String: Any] else { return false }
        return node["User"] as? Int == me && (node["Tags"] as? [String] ?? []).isEmpty
    }
}

/// A connection between two copies of Traffic.
final class Wire: @unchecked Sendable {
    private let descriptor: Int32
    init(_ descriptor: Int32) {
        self.descriptor = descriptor
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }
    deinit { Darwin.close(descriptor) }

    /// The longest that a read or a write may take.
    func setLimit(seconds: Int) {
        var time = timeval(tv_sec: seconds, tv_usec: 0)
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] { setsockopt(descriptor, SOL_SOCKET, option, &time, socklen_t(MemoryLayout<timeval>.size)) }
    }

    /// Ends the connection. A read that is waiting returns.
    func end() { shutdown(descriptor, SHUT_RDWR) }

    /// Empty once the connection has ended or nothing came in time.
    func read(_ most: Int = 65536) -> Data {
        var buffer = [UInt8](repeating: 0, count: most)
        let count = Darwin.read(descriptor, &buffer, most)
        return count > 0 ? Data(buffer[..<count]) : Data()
    }

    func readLine(most: Int) -> String? {
        var line = Data()
        while line.count < most {
            let byte = read(1)
            if byte.isEmpty { return nil }
            if byte[0] == 10 { return String(decoding: line, as: UTF8.self) }
            line += byte
        }
        return nil
    }

    @discardableResult func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { all in
            var rest = all[...]
            while !rest.isEmpty {
                let count = Darwin.write(descriptor, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count)
                if count <= 0 { return false }
                rest = rest.dropFirst(count)
            }
            return true
        }
    }

    static func connect(to host: String, port: Int, seconds: Int) -> Wire? {
        var hints = addrinfo(), found: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, String(port), &hints, &found) == 0, let first = found else { return nil }
        defer { freeaddrinfo(found) }
        let s = socket(first.pointee.ai_family, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        let wire = Wire(s)
        // Waits for the connection by hand, because the system's own limit is over a minute.
        let flags = fcntl(s, F_GETFL)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        if Darwin.connect(s, first.pointee.ai_addr, first.pointee.ai_addrlen) != 0 {
            var wait = pollfd(fd: s, events: Int16(POLLOUT), revents: 0), problem: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            guard errno == EINPROGRESS, poll(&wait, 1, Int32(seconds * 1000)) == 1,
                  getsockopt(s, SOL_SOCKET, SO_ERROR, &problem, &size) == 0, problem == 0 else { return nil }
        }
        _ = fcntl(s, F_SETFL, flags)
        return wire
    }
}

/// Lets your other machines read this one over Tailscale while the app is open.
///
/// It only listens inside this Mac. Tailscale passes connections on from your network and says
/// where each one came from, and only machines on your own account get an answer.
final class Share: @unchecked Sendable {
    static let port = 47800

    private final class Client {
        let wire: Wire, queue = DispatchQueue(label: "share"), includeLocal = Flag(), waiting = DispatchSemaphore(value: 4)
        init(_ wire: Wire) { self.wire = wire }
    }

    private let lock = NSLock()
    private var clients: [ObjectIdentifier: Client] = [:]
    private var input: FileHandle?
    private var stopped = false
    private let isAllowed: @Sendable (String) -> Bool
    private let disks: DiskWatch

    init(disks: DiskWatch = DiskWatch(), isAllowed: @escaping @Sendable (String) -> Bool = { Tailscale.isMine($0) }) { self.disks = disks; self.isAllowed = isAllowed }

    func start() {
        guard let port = listen() else { return }
        Thread.detachNewThread { [self] in
            while !lock.withLock({ stopped }) {
                if let tool = Tailscale.tool { offer(tool, port) }
                // Tailscale may be missing, signed out or still starting, or something else may have the port.
                for _ in 0..<60 where !lock.withLock({ stopped }) { Thread.sleep(forTimeInterval: 0.5) }
            }
        }
    }

    /// Starts answering on a free port inside this Mac, and returns it.
    func listen() -> Int? {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, size) == 0 && Darwin.listen(s, 8) == 0 && getsockname(s, $0, &size) == 0 }
        }
        guard s >= 0, ready else { return nil }
        // Programs that this app starts must not hold on to the connection.
        _ = fcntl(s, F_SETFD, FD_CLOEXEC)
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(s, nil, nil)
                if c < 0 { Thread.sleep(forTimeInterval: 0.5); continue }
                _ = fcntl(c, F_SETFD, FD_CLOEXEC)
                let wire = Wire(c)
                Thread.detachNewThread { self.answer(wire) }
            }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// Runs for as long as Tailscale passes connections on. The shell stops Tailscale's part when
    /// this app goes away for any reason, because its input closes.
    private func offer(_ tool: String, _ port: Int) {
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #"exec 3<&0; "$0" serve --tcp="$1" --proxy-protocol=1 "tcp://127.0.0.1:$2" 3<&- </dev/null & p=$!; (cat <&3; kill $p) & wait $p"#,
                             tool, String(Share.port), String(port)]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let running = lock.withLock { () -> Bool in
            guard !stopped, (try? process.run()) != nil else { return false }
            self.input = input.fileHandleForWriting
            return true
        }
        if running { process.waitUntilExit() }
        lock.withLock { try? self.input?.close(); self.input = nil }
    }

    /// The caller's address, from the line that Tailscale puts in front: `PROXY TCP4 from to port port`.
    static func caller(_ line: String) -> String? {
        let words = line.split(whereSeparator: \.isWhitespace)
        return words.count == 6 && words[0] == "PROXY" && words[1].hasPrefix("TCP") ? String(words[2]) : nil
    }

    private func answer(_ wire: Wire) {
        wire.setLimit(seconds: 5)
        guard let line = wire.readLine(most: 120), let from = Share.caller(line), isAllowed(from) else { return }
        // The other side writes every 10 seconds, so silence means that it has gone.
        wire.setLimit(seconds: 30)
        let client = Client(wire), id = ObjectIdentifier(client)
        lock.withLock { clients[id] = client }
        while let line = wire.readLine(most: 16384) {
            switch Question(line) {
            case .includeLocal(let on): client.includeLocal.value = on
            case .disk(let request): if let page = disks.page(request) { send(Frame(disk: page), to: [client]) }
            case nil: break
            }
        }
        wire.end()
        lock.withLock { clients[id] = nil }
    }

    /// Whether anyone is looking, and whether they want traffic that stays inside this Mac.
    func isWanted(includeLocal: Bool? = nil) -> Bool {
        lock.withLock { clients.values.contains { includeLocal == nil || $0.includeLocal.value == includeLocal } }
    }

    /// Sends news to everyone who is looking, or only to those who chose this way to count traffic.
    func send(_ frame: Frame, includeLocal: Bool? = nil) {
        let wanting = lock.withLock { clients.values.filter { includeLocal == nil || $0.includeLocal.value == includeLocal } }
        send(frame, to: wanting)
    }

    private func send(_ frame: Frame, to wanting: [Client]) {
        guard !wanting.isEmpty, let line = try? JSONEncoder().encode(frame) else { return }
        for client in wanting {
            // A slow connection misses a reading, so that they don't pile up here.
            guard client.waiting.wait(timeout: .now()) == .success else { continue }
            client.queue.async {
                if !client.wire.write(line + [10]) { client.wire.end() }
                client.waiting.signal()
            }
        }
    }

    func stop() {
        lock.withLock { stopped = true; try? input?.close(); input = nil; clients.values.forEach { $0.wire.end() } }
    }
}
