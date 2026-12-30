import SwiftUI
import TrafficCore

@main
struct TrafficApp: App {
    @State private var model = Model()

    var body: some Scene {
        Window("Traffic", id: "main") {
            ContentView().environment(model)
                .frame(minWidth: 900, minHeight: 480)
        }
        .defaultSize(width: 1080, height: 780)
    }
}

/// What the list of apps is measured by.
enum Measure: String, CaseIterable {
    case cpu = "CPU", gpu = "GPU", memory = "Memory", speed = "Network", data = "Data", disk = "Disk"
    var isNetwork: Bool { self == .data || self == .speed }
}

/// An app on a machine. An empty app means the whole machine.
struct Pick: Hashable {
    let machine: String
    let app: String
}

/// One app, with whatever is known about it. An app may use no network at all.
struct AppInfo: Identifiable {
    let id: Pick
    let machine: Machine
    let traffic: AppTraffic?
    let usage: AppUsage?
    let totalMemory: Int64
    let fanTop: Double?

    var isWhole: Bool { id.app.isEmpty }
    var isHere: Bool { machine.id == Fleet.here }
    var name: String { isWhole ? machine.name : id.app }
    var bundlePath: String? { traffic?.bundlePath ?? usage?.bundlePath }

    func amount(_ measure: Measure) -> Double {
        switch measure {
        case .data: Double(traffic?.bytes.total ?? 0)
        case .speed: Double(traffic?.rate.total ?? 0)
        case .cpu: usage?.load.cpu ?? 0
        case .gpu: usage?.load.gpu ?? 0
        case .memory: Double(usage?.load.memory ?? 0)
        case .disk: 0
        }
    }

    func text(_ measure: Measure) -> String {
        switch measure {
        case .data: size(traffic?.bytes.total ?? 0)
        case .speed: speed(traffic?.rate.total ?? 0)
        case .cpu: percent(usage?.load.cpu ?? 0)
        case .gpu: percent(usage?.load.gpu ?? 0)
        case .memory: memory(usage?.load.memory ?? 0)
        case .disk: ""
        }
    }
}

@MainActor @Observable
final class Model {
    private(set) var machines: [Machine] = []
    private(set) var reports: [String: Report] = [:]
    /// The machine being looked at, or nothing for the page with all of them.
    private(set) var current: String?
    /// The chosen app, or two to compare, in the order they were picked.
    private(set) var picked: [Pick] = []
    /// The last app picked on another machine, so that it can be compared with one here.
    private(set) var carried: Pick?
    var measure = Measure.cpu { didSet { if measure == .disk, place == nil { lookInFullest() } } }
    /// The folder being looked at on this machine, and what is known about it.
    private(set) var place: DiskRequest?
    private(set) var page: DiskPage?
    var includeLocal = false { didSet { fleet.setIncludeLocal(includeLocal) } }

    @ObservationIgnored private let fleet: Fleet
    @ObservationIgnored private let inbox = Inbox()

    /// Collects news from every machine, so that the window redraws once for all of it.
    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var reports: [String: Report] = [:]
        private var scheduled = false
        private var visible = true

        /// Returns whether the caller should arrange for the news to be shown.
        func add(_ report: Report) -> Bool {
            lock.withLock {
                reports[report.id] = report
                if scheduled || !visible { return false }
                scheduled = true
                return true
            }
        }
        func take() -> [String: Report] {
            lock.withLock { scheduled = false; defer { reports = [:] }; return reports }
        }
        func show(_ on: Bool) { lock.withLock { visible = on } }
    }

    init() {
        let reader = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/traffic-log")
        fleet = Fleet(reader: reader, sharing: true)
        let inbox = inbox
        fleet.start(onList: { [weak self] list in
            Task { @MainActor in self?.show(list) }
        }, onReport: { [weak self] report in
            guard inbox.add(report) else { return }
            // One redraw for each sample, however many machines there are.
            let interval = Double(Engine.interval), now = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.asyncAfter(deadline: .now() + interval - now.truncatingRemainder(dividingBy: interval)) { MainActor.assumeIsolated { self?.showNews() } }
        }, onDisk: { [weak self] machine, page in
            Task { @MainActor in self?.show(page, of: machine) }
        })
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [fleet] _ in fleet.stop() }
        // Nothing is drawn while no part of the window can be seen. Measuring carries on.
        center.addObserver(forName: NSApplication.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                let visible = NSApp.occlusionState.contains(.visible)
                inbox.show(visible)
                if visible { self?.showNews() }
            }
        }
    }

    private func show(_ list: [Machine]) {
        machines = list
        let online = Set(list.filter(\.online).map(\.id))
        reports = reports.filter { online.contains($0.key) }
        if let current, !online.contains(current) { open(nil) }
    }

    private func showNews() {
        let news = inbox.take()
        if !news.isEmpty { reports.merge(news) { $1 } }
        // The drive that is being looked at can be taken out.
        if let place, let current, reports[current]?.usage != nil, !drives.contains(where: { $0.name == place.drive }) {
            if drives.isEmpty { self.place = nil; page = nil; measure = .cpu } else { lookInFullest() }
        }
    }

    func open(_ machine: String?) {
        if let first = picked.first, first.machine != machine, !first.app.isEmpty { carried = first }
        current = machine
        place = nil
        page = nil
        if measure == .disk { if drives.isEmpty { measure = .cpu } else { lookInFullest() } }
        picked = machine.map { [Pick(machine: $0, app: "")] } ?? []
    }

    /// The drives that this machine can measure.
    var drives: [Disk] {
        guard let health = current.flatMap({ reports[$0]?.usage?.health }), health.measuresDisks == true else { return [] }
        return health.disks
    }

    private func lookInFullest() {
        func fullness(_ disk: Disk) -> Double { 1 - Double(disk.free) / Double(max(1, disk.total)) }
        if let disk = drives.max(by: { fullness($0) < fullness($1) }) { look(in: disk.name) }
    }

    func look(in drive: String, _ path: [String] = []) {
        let place = DiskRequest(drive: drive, path: path)
        if place != self.place { self.place = place; page = nil }
    }

    /// Opens a machine at one of its drives.
    func open(_ machine: String, drive: String) {
        open(machine)
        guard drives.contains(where: { $0.name == drive }) else { return }
        look(in: drive)
        measure = .disk
    }

    func measureAgain() {
        guard let current, let place else { return }
        page?.finished = nil
        fleet.ask(current, DiskRequest(drive: place.drive, path: place.path, again: true))
    }

    /// Keeps asking for the open folder while its drive is being measured.
    func followPlace() async {
        guard let current, let place else { return }
        while !Task.isCancelled {
            if page?.finished == nil { fleet.ask(current, place) }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func show(_ page: DiskPage, of machine: String) {
        // An answer about a folder that was left in the meantime is dropped.
        if machine == current, page.drive == place?.drive, page.path == place?.path, page != self.page { self.page = page }
    }

    /// The names of the picked apps on this machine, for the list.
    var selection: Set<String> {
        get { Set(picked.filter { $0.machine == current }.map(\.app)) }
        set {
            guard let current else { return }
            let before = picked.filter { $0.machine == current }.map(\.app)
            let all = before.filter(newValue.contains) + newValue.subtracting(before).sorted()
            // A third app takes the place of the second.
            picked = (all.count > 2 ? [all[0], all[all.count - 1]] : all).map { Pick(machine: current, app: $0) }
        }
    }

    /// What an app can be compared with: the picked app, and the one picked on another machine.
    func partners(for pick: Pick) -> [Pick] {
        var list = picked.prefix(1).filter { $0 != pick }
        if let carried, carried != pick, reports[carried.machine] != nil, !list.contains(carried) { list.append(carried) }
        return Array(list)
    }

    func compare(_ a: Pick, _ b: Pick) { picked = [a, b] }

    func machine(_ id: String) -> Machine? { machines.first { $0.id == id } }

    var apps: [AppInfo] {
        guard let current, let report = reports[current] else { return [] }
        let traffic = Dictionary(uniqueKeysWithValues: (report.traffic?.apps ?? []).map { ($0.id, $0) })
        let usage = Dictionary(uniqueKeysWithValues: (report.usage?.apps ?? []).map { ($0.id, $0) })
        let ids: [String] = measure.isNetwork ? Array(traffic.keys) : Array(usage.keys)
        let tie = measure.isNetwork ? Measure.data : .memory
        return ids.map { id in
            AppInfo(id: Pick(machine: current, app: id), machine: report.machine, traffic: traffic[id], usage: usage[id], totalMemory: report.usage?.totalMemory ?? 0, fanTop: nil)
        }
        .sorted { ($0.amount(measure), $0.amount(tie), $1.id.app) > ($1.amount(measure), $1.amount(tie), $0.id.app) }
    }

    var selected: [AppInfo] {
        guard let current else { return [] }
        return (picked.isEmpty ? [Pick(machine: current, app: "")] : picked).compactMap(info)
    }

    func info(_ pick: Pick) -> AppInfo? {
        guard let report = reports[pick.machine] else { return nil }
        return AppInfo(id: pick, machine: report.machine,
                       traffic: pick.app.isEmpty ? report.traffic?.everything : report.traffic?.apps.first { $0.id == pick.app },
                       usage: pick.app.isEmpty ? report.usage?.everything : report.usage?.apps.first { $0.id == pick.app },
                       totalMemory: report.usage?.totalMemory ?? 0, fanTop: report.usage?.health?.fanTop)
    }
}
