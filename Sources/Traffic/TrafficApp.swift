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
    case data = "Data used", speed = "Network now", cpu = "CPU", gpu = "GPU", memory = "Memory"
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
        }
    }

    func text(_ measure: Measure) -> String {
        switch measure {
        case .data: size(traffic?.bytes.total ?? 0)
        case .speed: speed(traffic?.rate.total ?? 0)
        case .cpu: percent(usage?.load.cpu ?? 0)
        case .gpu: percent(usage?.load.gpu ?? 0)
        case .memory: memory(usage?.load.memory ?? 0)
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
    var measure = Measure.cpu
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
    }

    func open(_ machine: String?) {
        if let first = picked.first, first.machine != machine, !first.app.isEmpty { carried = first }
        current = machine
        picked = machine.map { [Pick(machine: $0, app: "")] } ?? []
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
            AppInfo(id: Pick(machine: current, app: id), machine: report.machine, traffic: traffic[id], usage: usage[id], totalMemory: report.usage?.totalMemory ?? 0)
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
                       totalMemory: report.usage?.totalMemory ?? 0)
    }
}
