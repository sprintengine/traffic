import XCTest
@testable import TrafficCore

final class TrafficCoreTests: XCTestCase {
    let header = ",interface,state,bytes_in,bytes_out,"

    func engine() -> Engine { Engine { _, name in Owner(app: name, label: name) } }
    func sample(_ lines: String...) -> Sample { Sample(lines: [header] + lines) }

    func testParsesBothAddressFamiliesAndOddNames() {
        let s = sample("a, b.c.42,,,30,12,",
                       "tcp4 10.0.0.2:5000<->1.1.1.1:443,en0,Established,10,4,",
                       "tcp6 fe80::1%en0.5001<->2606:4700::1.443,en0,Established,20,8,",
                       "tcp4 *:22<->*:*,,Listen,,,")
        XCTAssertEqual(s.processes[42]?.name, "a, b.c")
        let remotes = Set(s.processes[42]!.connections.values.map { "\($0.remote.host) \($0.remote.port)" })
        XCTAssertEqual(remotes, ["1.1.1.1 443", "2606:4700::1 443"])
        XCTAssertEqual(s.listeningPorts[22], 42)
    }

    func testASampleIsNotCutWhereTheOutputPauses() {
        var reader = SampleReader()
        let text = "\(header)\na.1,,,5000,0,\nb.2,,,7000,0,\n"
        let e = engine()
        var count = 0
        // Each sample arrives in two pieces, as it does from the real nettop.
        for _ in 0..<5 {
            for piece in [text.prefix(60), text.dropFirst(60)] {
                for s in reader.read(piece.utf8) { e.add(s); count += 1; XCTAssertEqual(s.processes.count, 2) }
            }
        }
        XCTAssertEqual(count, 4)
        XCTAssertEqual(e.snapshot(includeLocal: true).everything.bytes, Bytes())
    }

    func testCountsOnlyNewBytesAndKeepsThemAfterTheConnectionCloses() {
        let e = engine(), flow = "tcp4 10.0.0.2:5000<->1.1.1.1:443,en0,Established"
        e.add(sample("app.1,,,1000,100,", "\(flow),1000,100,"))
        e.add(sample("app.1,,,1500,150,", "\(flow),1500,150,"))
        // It closes after 20 more bytes, which only the process total shows.
        e.add(sample("app.1,,,1520,150,"))
        e.add(sample("app.1,,,1520,150,"))
        let app = e.snapshot(includeLocal: false).apps[0]
        XCTAssertEqual(app.bytes, Bytes(down: 520, up: 50))
        XCTAssertEqual(app.history.reduce(Bytes(), +), app.bytes)
        XCTAssertEqual(app.rows.map(\.kind), [.web])
        e.add(sample())
        XCTAssertEqual(e.snapshot(includeLocal: false).apps[0].bytes, Bytes(down: 520, up: 50))
    }

    func testCountsAProcessThatStartedAndFinishedBetweenSamples() {
        let e = engine()
        e.add(sample())
        e.add(sample("curl.9,,,3000,50,"))
        XCTAssertEqual(e.snapshot(includeLocal: false).everything.bytes, Bytes(down: 3000, up: 50))
    }

    func testLocalTrafficIsHiddenAndVPNTrafficIsCountedOnceInTheTotal() {
        let e = engine()
        e.add(sample())
        e.add(sample("ssh.1,,,100,0,", "tcp4 100.64.0.1:5000<->100.64.0.2:22,utun4,Established,100,0,",
                     "tailscaled.2,,,130,0,", "udp4 10.0.0.2:41641<->9.9.9.9:41641,en0,,130,0,",
                     "db.3,,,999,0,", "tcp4 127.0.0.1:5432<->127.0.0.1:6000,lo0,Established,999,0,"))
        let s = e.snapshot(includeLocal: false)
        XCTAssertEqual(s.everything.bytes.down, 130)
        XCTAssertEqual(Set(s.apps.map(\.name)), ["ssh", "tailscaled"])
        XCTAssertEqual(s.apps.first { $0.name == "ssh" }?.rows[0].kind, .ssh)
        XCTAssertEqual(s.apps.first { $0.name == "tailscaled" }?.rows[0].kind, .vpn)
        XCTAssertEqual(e.snapshot(includeLocal: true).apps.count, 3)
    }

    func testEachEndOfALocalConnectionNamesTheOther() {
        let e = engine()
        e.add(sample())
        e.add(sample("db.3,,,9,0,", "tcp4 *:5432<->*:*,,Listen,,,", "tcp4 127.0.0.1:5432<->127.0.0.1:6000,lo0,Established,9,0,",
                     "web.4,,,0,9,", "tcp4 127.0.0.1:6000<->127.0.0.1:5432,lo0,Established,0,9,"))
        let rows = e.snapshot(includeLocal: true).everything.rows
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: rows.map { ($0.process, $0.remote) }),
                       ["db": "web on this Mac", "web": "db on this Mac"])
        XCTAssertEqual(rows.map(\.kind), [.database, .database])
    }

    func testOnlyAConnectionThatKeepsTalkingBecomesLive() {
        let e = engine()
        let chatty = "tcp4 10.0.0.2:1<->1.1.1.1:443,en0,Established", idle = "tcp4 10.0.0.2:2<->1.0.0.1:443,en0,Established"
        for t in 0..<90 {
            e.add(sample("app.1,,,\(t * 10 + (t > 0 ? 500 : 0)),0,", "\(chatty),\(t * 10),0,", "\(idle),\(t > 0 ? 500 : 0),0,"))
        }
        let kinds = Dictionary(uniqueKeysWithValues: e.snapshot(includeLocal: false).apps[0].kinds.map { ($0.kind, $0.bytes.down) })
        XCTAssertEqual(kinds, [.live: 890, .web: 500])
    }

    func testAddsUpProcessorAndMemoryForEachApp() {
        let e = UsageEngine(cores: 10) { Owner(app: $0 < 10 ? "Web" : "Mail", label: "p\($0)") }
        _ = e.add(UsageEngine.parse("1 0:10.00 100\n2 1:00.00 200\n10 1-01:00:00.00 50\n"), whole: Load(), at: 100)
        let s = e.add(UsageEngine.parse("1 0:12.00 100\n2 1:01.00 200\n10 1-01:00:00.50 50\n"), whole: Load(cpu: 0.4, memory: 9), at: 102)
        let web = s.apps.first { $0.id == "Web" }!, mail = s.apps.first { $0.id == "Mail" }!
        XCTAssertEqual(web.load.cpu, 0.15, accuracy: 1e-9) // 3 seconds of work in 2 seconds on 10 cores
        XCTAssertEqual(web.load.memory, 300 * 1024)
        XCTAssertEqual(mail.load.cpu, 0.025, accuracy: 1e-9)
        XCTAssertEqual(s.everything.load, Load(cpu: 0.4, memory: 9))
        XCTAssertEqual(e.add([:], whole: Load(), at: 104).apps.count, 0)
    }

    func testSplitsAnAppIntoItsWindowsAndWhatTheyDo() {
        let e = UsageEngine(cores: 10, findOwner: { Owner(app: "Web", label: "Helper", role: $0 < 3 ? "Windows and tabs" : "Drawing") },
                            findWork: { Threads.split(["drawing": Double($0), "running its code": 1], cpu: $1) })
        var a = UsageEngine.parse("1 0:10.00 100\n2 0:10.00 100\n3 0:10.00 100\n")
        a[3]!.gpu = 5
        _ = e.add(a, whole: Load(), at: 100)
        var b = UsageEngine.parse("1 0:12.00 100\n2 0:10.00 100\n3 0:10.00 100\n")
        b[3]!.gpu = 6
        let app = e.add(b, whole: Load(), at: 102).apps[0]
        let windows = app.processes.first { $0.name == "Windows and tabs" }!
        XCTAssertEqual(windows.members.map(\.pid), [1, 2])
        XCTAssertEqual(windows.members[0].load.cpu, 0.1, accuracy: 1e-9)
        XCTAssertEqual(windows.members[0].work.map(\.cpu).reduce(0, +), 0.1, accuracy: 1e-9)
        XCTAssertEqual(windows.members[1].work, [])
        XCTAssertEqual(app.load.gpu, 0.5, accuracy: 1e-9)
        // Closing a window lowers the counter, which must not count as use.
        b[3]!.gpu = 1
        XCTAssertEqual(e.add(b, whole: Load(), at: 104).apps[0].load.gpu, 0)
    }

    func testNamesTheJobOfEachBrowserProcess() {
        XCTAssertEqual(Owners.role(name: "Web Helper", arguments: ["x", "--type=renderer"]), "Windows and tabs")
        XCTAssertEqual(Owners.role(name: "Web Helper", arguments: ["x", "--type=renderer", "--extension-process"]), "Extensions")
        XCTAssertEqual(Owners.role(name: "Web Helper", arguments: ["x", "--type=utility", "--utility-sub-type=network.mojom.NetworkService"]), "Network")
        XCTAssertNil(Owners.role(name: "zsh", arguments: ["zsh"]))
    }

    func testAStreamFromAnotherMacRebuildsTheSameHistory() throws {
        let e = engine(), flow = "tcp4 10.0.0.2:5000<->1.1.1.1:443,en0,Established"
        var keeper = HistoryKeeper(limit: Engine.historyCount, empty: Bytes()), received: Snapshot?
        for t in 0..<320 {
            var lines = ["app.1,,,\(t * t),0,", "\(flow),\(t * t),0,"]
            if t > 5 { lines += ["late.2,,,\(t),0,"] }
            e.add(Sample(lines: [header] + lines))
            let line = try JSONEncoder().encode(Frame(traffic: e.snapshot(includeLocal: false).newest))
            received = try JSONDecoder().decode(Frame.self, from: line).traffic!.restored(&keeper)
        }
        let direct = e.snapshot(includeLocal: false)
        XCTAssertEqual(received!.everything.history, direct.everything.history)
        for app in direct.apps { XCTAssertEqual(received!.apps.first { $0.id == app.id }!.history, app.history) }
    }

    func testFindsYourComputersAndUsesYourSSHSettings() {
        let status = """
        {"Self":{"HostName":"here"},"Peer":{
        "a":{"HostName":"Laptop","DNSName":"laptop.tail1234.ts.net.","OS":"macOS","Online":true},
        "b":{"HostName":"Old","DNSName":"old.tail1234.ts.net.","OS":"macOS","Online":false},
        "c":{"HostName":"PC","DNSName":"pc.tail1234.ts.net.","OS":"windows","Online":true,"TailscaleIPs":["100.64.0.9"]},
        "d":{"HostName":"Phone","DNSName":"phone.tail1234.ts.net.","OS":"iOS","Online":true}}}
        """
        let found = Machine.parse(Data(status.utf8), hosts: ["100.64.0.9": "my-pc"])
        XCTAssertEqual(found.map(\.name), ["Laptop", "Old", "PC"])
        XCTAssertEqual(found.map(\.destination), ["laptop.tail1234.ts.net", "old.tail1234.ts.net", "my-pc"])
        XCTAssertEqual(found.map(\.online), [true, false, true])
        XCTAssertEqual(found.map(\.address), [nil, nil, "100.64.0.9"])
        // SSH settings that use the short name.
        XCTAssertEqual(Machine.parse(Data(status.utf8), hosts: ["pc": "my-pc"]).last?.destination, "my-pc")
    }

    func testLeavesOutSensorsThatMakeNoSense() {
        XCTAssertEqual(Sensors.hottest([-22.1, 0, 38.6, 35, 900]), 38.6)
        XCTAssertNil(Sensors.hottest([-22.1]))
        XCTAssertTrue(Sensors.isChip("PMU tdie1"))
        XCTAssertFalse(Sensors.isChip("PMU tcal"))
        XCTAssertFalse(Sensors.isChip("gas gauge battery"))
    }

    func testReadsTheTemperatureAndFanOfAPC() throws {
        func line(_ more: String) -> Data {
            Data("""
            {"cores":4,"memoryTotal":100,"memoryUsed":50,"cpu":0.5,"gpu":0.1\(more),"net":[0,0],"names":{},"totals":{},"sockets":[],"listening":{},
            "health":{"system":"Windows 11","uptime":1,"swapUsed":0,"disks":[],"lowOnMemory":false,"hot":false},"procs":[]}
            """.utf8)
        }
        let reader = CounterReader()
        _ = try reader.read(line(#","temperature":61,"fan":0.4"#), includeLocal: false)
        let load = try XCTUnwrap(reader.read(line(#","temperature":62,"fan":0"#), includeLocal: false).usage).everything
        XCTAssertEqual(load.load.temperature, 62)
        XCTAssertEqual(load.history.last?.fan, 0)
        // A PC without an NVIDIA card.
        XCTAssertNil(try XCTUnwrap(reader.read(line(""), includeLocal: false).usage).everything.load.temperature)
    }

    func testSharesOnlyWithTheSameAccount() {
        let status: [String: Any] = ["Self": ["UserID": 7]]
        XCTAssertTrue(Tailscale.sameOwner(status: status, who: ["Node": ["User": 7]]))
        XCTAssertFalse(Tailscale.sameOwner(status: status, who: ["Node": ["User": 8]]))
        XCTAssertFalse(Tailscale.sameOwner(status: status, who: ["Node": ["User": 7, "Tags": ["tag:server"]]]))
        XCTAssertFalse(Tailscale.sameOwner(status: [:], who: ["Node": [:]]))
        XCTAssertEqual(Share.caller("PROXY TCP4 100.64.0.9 100.64.0.1 56081 47800\r"), "100.64.0.9")
        XCTAssertNil(Share.caller("1"))
    }

    func testAnswersAnAllowedMachineAndHangsUpOnOthers() throws {
        let share = Share { $0 == "100.64.0.9" }
        let port = try XCTUnwrap(share.listen())
        let stranger = try XCTUnwrap(Wire.connect(to: "127.0.0.1", port: port, seconds: 2))
        stranger.setLimit(seconds: 3)
        stranger.write(Data("PROXY TCP4 100.64.0.8 100.64.0.1 5 6\r\n0\n".utf8))
        XCTAssertNil(stranger.readLine(most: 1000))
        XCTAssertFalse(share.isWanted())

        let mine = try XCTUnwrap(Wire.connect(to: "127.0.0.1", port: port, seconds: 2))
        mine.setLimit(seconds: 3)
        mine.write(Data("PROXY TCP4 100.64.0.9 100.64.0.1 5 6\r\n1\n".utf8))
        for _ in 0..<100 where !share.isWanted(includeLocal: true) { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(share.isWanted(includeLocal: true))
        XCTAssertFalse(share.isWanted(includeLocal: false))
        share.send(Frame(traffic: engine().snapshot(includeLocal: true)), includeLocal: true)
        let line = try XCTUnwrap(mine.readLine(most: 100_000))
        XCTAssertNotNil(try JSONDecoder().decode(Frame.self, from: Data(line.utf8)).traffic)
        share.stop()
    }

    func testLeavesOutIncludedSSHSettings() {
        let text = "Include /Volumes/Work Drive/config\n  include = /Volumes/a\nInclude ~/.ssh/more\nHost a\n  HostName Volumes"
        XCTAssertEqual(Machine.withoutIncludes(text), "Host a\n  HostName Volumes")
    }

    func testReadsThreadsAndMemoryFromTop() {
        let r = ProcessLog.parseTop("PID   #TH    MEM\n164  66     2992K \n0  657/11 1.5G+\n9 2 N/A\n")
        XCTAssertEqual(r[164]?.threads, 66); XCTAssertEqual(r[164]?.memory, 2992 * 1024)
        XCTAssertEqual(r[0]?.threads, 657); XCTAssertEqual(r[0]?.memory, 1_610_612_736)
        XCTAssertNil(r[9]?.memory)
    }

    func testTheLogStaysUnderItsCapAndRepairsATornLine() throws {
        let path = NSTemporaryDirectory() + "traffic-log-\(UUID().uuidString).jsonl"
        defer { for p in [path, path + ".1"] { try? FileManager.default.removeItem(atPath: p) } }
        try Data("{\"torn".utf8).write(to: URL(fileURLWithPath: path))
        for i in 0..<50 { try ProcessLog.append(Data("{\"n\":\(i)}".utf8), to: path, cap: 100) }
        let new = try String(contentsOfFile: path, encoding: .utf8), old = try String(contentsOfFile: path + ".1", encoding: .utf8)
        XCTAssertLessThanOrEqual(new.utf8.count + old.utf8.count, 100)
        XCTAssertTrue(new.hasSuffix("{\"n\":49}\n"))
        XCTAssertTrue((old + new).split(separator: "\n").allSatisfy { $0.hasSuffix("}") })
    }

    func testLabelsShowTheDestinationButNotSecrets() {
        XCTAssertEqual(Owners.label(name: "ssh", arguments: ["ssh", "-p", "2222", "-tt", "-i", "key", "dev@build-box", "ls"]), "ssh dev@build-box")
        XCTAssertEqual(Owners.label(name: "ssh", arguments: ["ssh", "-p2222", "-oFoo=yes", "build-box"]), "ssh build-box")
        XCTAssertEqual(Owners.label(name: "ssh", arguments: ["ssh: /tmp/a.sock [mux]", "", ""]), "ssh")
        XCTAssertEqual(Owners.label(name: "node", arguments: ["node", "/srv/server.js", "--token=abc"]), "node server.js")
        XCTAssertEqual(Owners.label(name: "Python", arguments: ["python3", "-m", "http.server"]), "Python http.server")
        XCTAssertEqual(Owners.label(name: "curl", arguments: ["curl", "-H", "Authorization: abc"]), "curl")
    }

    func testGroupsHelpersUnderTheOutermostApp() {
        XCTAssertEqual(Owners.group(path: "/Applications/Web.app/Contents/Helpers/Web Helper.app/Contents/MacOS/Web Helper", name: "x").app, "Web")
        XCTAssertEqual(Owners.group(path: "/usr/libexec/configd", name: "x").app, "macOS")
        XCTAssertEqual(Owners.group(path: "/usr/libexec/sshd-session", name: "x").app, "SSH into this Mac")
        XCTAssertEqual(Owners.group(path: "/System/Applications/Mail.app/Contents/MacOS/Mail", name: "x").app, "Mail")
    }

    func testMeasuresFoldersAndCountsAFileWithTwoNamesOnce() throws {
        let root = NSTemporaryDirectory() + "traffic-disk-\(UUID().uuidString)", files = FileManager.default
        defer { try? files.removeItem(atPath: root) }
        try files.createDirectory(atPath: root + "/big/deep", withIntermediateDirectories: true)
        try files.createDirectory(atPath: root + "/small", withIntermediateDirectories: true)
        try Data(repeating: 1, count: 400_000).write(to: URL(fileURLWithPath: root + "/big/deep/film"))
        try files.linkItem(atPath: root + "/big/deep/film", toPath: root + "/big/deep/same film")
        try Data(repeating: 1, count: 200_000).write(to: URL(fileURLWithPath: root + "/picture"))
        try Data(repeating: 1, count: 4096).write(to: URL(fileURLWithPath: root + "/small/note"))
        try files.createSymbolicLink(atPath: root + "/loop", withDestinationPath: root)
        let scan = DiskScan(root: root, least: 100_000)
        scan.start()
        scan.wait()
        let page = scan.page(drive: "", path: [])
        XCTAssertEqual(page.items.map(\.name), ["big", "picture"])
        XCTAssertEqual(page.items.map(\.isFolder), [true, false])
        XCTAssertTrue((400_000..<450_000).contains(page.items[0].bytes))
        XCTAssertEqual(page.smaller, 4096)
        XCTAssertEqual(page.bytes, page.items.reduce(page.smaller) { $0 + $1.bytes })
        XCTAssertEqual(page.measured, 8)
        XCTAssertNotNil(page.finished)
        XCTAssertEqual(scan.page(drive: "", path: ["big", "deep"]).items.count, 1)
        XCTAssertEqual(scan.page(drive: "", path: ["gone"]).items.count, 0)
    }

    func testAStoppedMeasurementLetsGoOfItsFolders() throws {
        let root = NSTemporaryDirectory() + "traffic-disk-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/a/b", withIntermediateDirectories: true)
        let scan = DiskScan(root: root, least: 0)
        scan.start()
        scan.wait()
        XCTAssertEqual(scan.page(drive: "", path: []).items.map(\.name), ["a"])
        scan.stop()
        XCTAssertEqual(scan.page(drive: "", path: []).items.count, 0)
    }

    func testAsksAboutADiskOverTheConnection() throws {
        guard case .disk(let request)? = Question(#"{"drive":"Disk","path":["Users"],"again":false}"#) else { return XCTFail() }
        XCTAssertEqual(request, DiskRequest(drive: "Disk", path: ["Users"]))
        if case .includeLocal(true)? = Question("1") {} else { XCTFail() }
        XCTAssertNil(Question("hello"))
        // Only the drives that are listed can be measured.
        XCTAssertNil(DiskWatch().page(DiskRequest(drive: "../etc")))
    }

    func testReadsNewsFromACopyThatCannotMeasureDisks() throws {
        let old = #"{"system":"macOS 26.2","uptime":1,"swapUsed":0,"disks":[],"lowOnMemory":false,"hot":false}"#
        XCTAssertNil(try JSONDecoder().decode(Health.self, from: Data(old.utf8)).measuresDisks)
    }
}
