import SwiftUI
import TrafficCore

struct ContentView: View {
    @Environment(Model.self) private var model

    var body: some View {
        if let id = model.current, let machine = model.machine(id) {
            MachineView(machine: machine, report: model.reports[id]).id(id)
                .navigationTitle(machine.name)
        } else {
            FleetView().navigationTitle("Traffic")
        }
    }
}

struct MachineView: View {
    @Environment(Model.self) private var model
    let machine: Machine
    let report: Report?

    var body: some View {
        NavigationSplitView {
            Sidebar().navigationSplitViewColumnWidth(min: 320, ideal: 340, max: 460)
        } detail: {
            if let problem = report?.problem {
                ContentUnavailableView(problem, systemImage: "wifi.slash")
            } else if report?.usage == nil {
                ProgressView()
            } else if model.measure == .disk {
                DiskView(machine: machine)
            } else {
                let apps = model.selected
                DetailView(apps: apps, networkFirst: model.measure.isNetwork).id(apps.map(\.id))
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("All machines", systemImage: "chevron.backward") { model.open(nil) }
            }
        }
    }
}

/// What is on the machine, below the switch that says what it is measured by.
struct Sidebar: View {
    @Environment(Model.self) private var model

    var body: some View {
        @Bindable var model = model
        let hasDrives = !model.drives.isEmpty
        Group { if model.measure == .disk { DriveList() } else { AppList() } }
            // Kept out of the toolbar, which hides it in a menu when the window is narrow.
            .safeAreaInset(edge: .top) {
                Picker("Measure", selection: $model.measure) {
                    ForEach(Measure.allCases.filter { $0 != .disk || hasDrives }, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .help("Network is what passes now. Data is everything since Traffic started watching.")
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
    }
}

struct AppList: View {
    @Environment(Model.self) private var model

    var body: some View {
        @Bindable var model = model
        let apps = model.apps, measure = model.measure
        let largest = apps.first?.amount(measure) ?? 0
        List(selection: $model.selection) {
            if let current = model.current, let whole = model.info(Pick(machine: current, app: "")) {
                HStack(spacing: 10) {
                    AppIcon(app: whole, side: 28)
                    Text(whole.name).fontWeight(.medium).lineLimit(1)
                    Spacer()
                    Text(whole.text(measure)).monospacedDigit()
                }
                .padding(.vertical, 4)
                .tag("")
            }
            ForEach(apps) { app in
                AppRow(app: app, measure: measure, largest: largest).tag(app.id.app)
                    .contextMenu {
                        ForEach(model.partners(for: app.id), id: \.self) { other in
                            if let info = model.info(other) {
                                Button("Compare with \(info.name)" + (other.machine == app.id.machine ? "" : " on \(info.machine.name)")) {
                                    model.compare(other, app.id)
                                }
                            }
                        }
                    }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if measure.isNetwork {
                Toggle("Include traffic that stays inside this machine", isOn: $model.includeLocal)
                    .toggleStyle(.checkbox)
                    .help("Apps on the same machine that talk to each other. That traffic never reaches the network.")
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct AppRow: View {
    let app: AppInfo
    let measure: Measure
    let largest: Double

    var body: some View {
        let share = largest > 0 ? min(1, app.amount(measure) / largest) : 0
        HStack(spacing: 10) {
            AppIcon(app: app, side: 28)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(app.name).lineLimit(1)
                    Spacer()
                    Text(app.text(measure)).monospacedDigit().foregroundStyle(.secondary)
                }
                if measure.isNetwork {
                    KindBar(parts: (app.traffic?.kinds ?? []).map { ($0.kind, measure == .speed ? $0.rate.total : $0.bytes.total) }, share: share)
                } else {
                    GeometryReader { g in
                        Capsule().fill(Color.primary.opacity(0.45)).frame(width: share > 0 ? max(4, g.size.width * share) : 0)
                    }
                    .frame(height: 6)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// One app, or two in columns. Two apps share every scale, so their charts can be compared.
struct DetailView: View {
    let apps: [AppInfo]
    let networkFirst: Bool
    /// The moment being pointed at, in seconds before now. Every chart shows the same one.
    @State private var hovered: Int?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                columns { app in
                    HStack(spacing: 12) {
                        AppIcon(app: app, side: 40)
                        VStack(alignment: .leading) {
                            Text(app.name).font(.title2.weight(.semibold)).lineLimit(1)
                            if !app.isWhole, apps.contains(where: { !$0.isHere }) {
                                Text(app.machine.name).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
                if networkFirst { network }
                usage
                if !networkFirst { network }
            }
            .padding(24)
        }
        .background(Color.ground)
    }

    private func columns(@ViewBuilder _ content: @escaping (AppInfo) -> some View) -> some View {
        HStack(alignment: .top, spacing: 18) {
            ForEach(apps) { content($0).frame(maxWidth: .infinity, alignment: .topLeading) }
        }
    }

    @ViewBuilder private var usage: some View {
        if apps.count == 1 {
            HStack(alignment: .top, spacing: 18) {
                cpu(apps[0])
                if hasGPU { gpu(apps[0]) }
                memoryUse(apps[0])
            }
            if let load = apps[0].usage?.load, load.temperature != nil || load.fan != nil {
                HStack(alignment: .top, spacing: 18) { temperature(apps[0]); fan(apps[0]) }
            }
        } else {
            columns(cpu)
            if hasGPU { columns(gpu) }
            columns(memoryUse)
        }
        if apps.contains(where: { ($0.usage?.processes.count ?? 0) > 1 }) {
            columns { app in
                if let processes = app.usage?.processes, !processes.isEmpty { ProcessList(processes: processes).raised() } else { Color.clear.frame(height: 0) }
            }
        }
    }

    private var hasGPU: Bool { apps.contains { $0.machine.system != .linux } }

    private func gpu(_ app: AppInfo) -> some View {
        UsageChart(name: "GPU", now: app.usage.map { percent($0.load.gpu) } ?? "Not running",
                   values: app.usage?.history.map(\.gpu) ?? [], top: top(whole: 1, \.gpu), format: percent, hovered: $hovered)
    }

    @ViewBuilder private func temperature(_ app: AppInfo) -> some View {
        if let now = app.usage?.load.temperature {
            UsageChart(name: app.machine.temperatureName, now: degrees(now), values: app.usage?.history.map { $0.temperature ?? 0 } ?? [],
                       top: 100, format: degrees, hovered: $hovered)
        }
    }

    @ViewBuilder private func fan(_ app: AppInfo) -> some View {
        if let now = app.usage?.load.fan {
            UsageChart(name: app.machine.fanName, now: fanSpeed(now, top: app.fanTop), values: app.usage?.history.map { $0.fan ?? 0 } ?? [],
                       top: 1, format: { fanSpeed($0, top: app.fanTop) }, hovered: $hovered)
        }
    }

    private func cpu(_ app: AppInfo) -> some View {
        UsageChart(name: "CPU", now: app.usage.map { percent($0.load.cpu) } ?? "Not running",
                   values: app.usage?.history.map(\.cpu) ?? [], top: top(whole: 1, \.cpu), format: percent, hovered: $hovered)
            .help("The share of the whole machine's processor. Activity Monitor counts each core as 100% instead.")
    }

    private func memoryUse(_ app: AppInfo) -> some View {
        let total = apps.map(\.totalMemory).max() ?? 0
        let used = app.usage.map { memory($0.load.memory) } ?? "Not running"
        return UsageChart(name: "Memory", now: app.isWhole ? "\(used) of \(wholeSize(app.totalMemory))" : used,
                          values: app.usage?.history.map { Double($0.memory) } ?? [],
                          top: top(whole: Double(total)) { Double($0.memory) }, format: { memory(Int64($0)) }, hovered: $hovered)
    }

    /// The top of the scale: all there is when the whole Mac is shown, otherwise what fits the data.
    private func top(whole: Double, _ value: (Load) -> Double) -> Double {
        if apps.contains(where: \.isWhole) { return whole }
        return max(apps.flatMap { $0.usage?.history ?? [] }.map(value).max() ?? 0, 0.01) * 1.15
    }

    @ViewBuilder private var network: some View {
        let traffic = apps.compactMap(\.traffic)
        if !traffic.isEmpty {
            let history = traffic.flatMap(\.history)
            let peak = Bytes(down: history.map(\.down).max() ?? 0, up: history.map(\.up).max() ?? 0)
            columns { app in
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Network").font(.headline)
                        Spacer()
                        Amounts(bytes: app.traffic?.rate ?? Bytes(), format: speed, width: 92)
                    }
                    HistoryChart(history: app.traffic?.history ?? [], peak: peak, hovered: $hovered)
                    Text("\(app.text(.data)) since Traffic started watching").foregroundStyle(.secondary)
                }
                .raised()
            }
            let totals = traffic.flatMap(\.kinds).reduce(into: [Kind: Int64]()) { $0[$1.kind, default: 0] += $1.bytes.total }
            ForEach(totals.keys.sorted { (totals[$0]!, $1.rawValue) > (totals[$1]!, $0.rawValue) }, id: \.self) { kind in
                columns { KindSection(app: $0, kind: kind, explain: apps.count == 1).raised() }
            }
        }
    }
}

struct ProcessList: View {
    let processes: [ProcessLoad]
    @State private var showAll = false
    @State private var open: Set<String> = []

    var body: some View {
        let sorted = processes.sorted { ($0.load.memory, $1.name) > ($1.load.memory, $0.name) }
        VStack(spacing: 8) {
            ForEach(showAll ? sorted : Array(sorted.prefix(8))) { p in
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open.contains(p.name) ? 90 : 0))
                        .opacity(p.members.isEmpty ? 0 : 1).frame(width: 14)
                    Text(p.count > 1 ? "\(p.name) (\(p.count))" : p.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    LoadText(load: p.load)
                }
                .contentShape(Rectangle())
                .onTapGesture { if !p.members.isEmpty { open.formSymmetricDifference([p.name]) } }
                .accessibilityAddTraits(p.members.isEmpty ? [] : .isButton)
                if open.contains(p.name) {
                    ForEach(p.members) { MemberRow(member: $0) }
                }
            }
            if sorted.count > 8 {
                Button(showAll ? "Show fewer" : "Show \(sorted.count - 8) more") { showAll.toggle() }
                    .buttonStyle(.link).padding(.leading, 18).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// One process, which for a browser-style app is often one window or tab.
struct MemberRow: View {
    let member: Member

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1)
                if !member.work.isEmpty {
                    Text(member.work.map { "\($0.name) \(percent($0.cpu))" }.joined(separator: ", ")).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            LoadText(load: member.load)
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 18)
    }

    private var title: String {
        guard let started = member.started else { return "Process \(member.pid)" }
        let today = Calendar.current.isDateInToday(started)
        return "Opened \(started.formatted(today ? .dateTime.hour().minute() : .dateTime.weekday().hour().minute())), process \(member.pid)"
    }
}

struct LoadText: View {
    let load: Load

    var body: some View {
        HStack(spacing: 4) {
            if load.gpu >= 0.005 { Text("GPU \(percent(load.gpu))").foregroundStyle(.secondary).fixedSize() }
            Text(percent(load.cpu)).frame(width: 52, alignment: .trailing)
            Text(memory(load.memory)).frame(width: 72, alignment: .trailing)
        }
        .monospacedDigit()
    }
}

/// A line through evenly spaced samples, with the newest at the right edge. Drawn by hand,
/// because a chart library costs several times as much to redraw.
struct Trace: Shape {
    let values: [Double]
    /// The value at the top edge. The bottom edge is zero.
    let top: Double
    var filled = false

    func path(in rect: CGRect) -> Path {
        guard values.count > 1, top > 0 else { return Path() }
        let step = rect.width * CGFloat(Engine.interval) / CGFloat(Engine.historySeconds)
        var path = Path()
        for (i, value) in values.enumerated() {
            let point = CGPoint(x: rect.maxX - CGFloat(values.count - 1 - i) * step, y: rect.maxY - rect.height * CGFloat(min(1, value / top)))
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        if filled {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX - CGFloat(values.count - 1) * step, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

/// One line on its scale, with the moment that is being pointed at.
struct TraceView: View {
    let values: [Double]
    let top: Double
    var strength = 0.75
    @Binding var hovered: Int?

    var body: some View {
        ZStack {
            Trace(values: values, top: top, filled: true).fill(Color.primary.opacity(strength / 7))
            Trace(values: values, top: top).stroke(Color.primary.opacity(strength), lineWidth: 1.5)
        }
        .overlay {
            GeometryReader { g in
                if let hovered {
                    Rectangle().fill(Color.primary.opacity(0.3)).frame(width: 1)
                        .offset(x: g.size.width * (1 + CGFloat(hovered) / CGFloat(Engine.historySeconds)))
                }
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let point) = phase, g.size.width > 0 else { hovered = nil; return }
                        let x = Int((point.x / g.size.width - 1) * CGFloat(Engine.historySeconds))
                        // Only whole samples, so that the view isn't redrawn for every pixel.
                        let snapped = min(0, x / Engine.interval * Engine.interval)
                        if hovered != snapped { hovered = snapped }
                    }
            }
        }
    }
}

/// The sample at a number of seconds before now.
func sample<T>(_ values: [T], at seconds: Int) -> T? {
    let i = values.count - 1 + seconds / Engine.interval
    return values.indices.contains(i) ? values[i] : nil
}

/// The last five minutes of one number.
struct UsageChart: View {
    let name: String
    let now: String
    let values: [Double]
    let top: Double
    let format: (Double) -> String
    @Binding var hovered: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(name).font(.headline)
                Spacer()
                // A narrow card shows only the first part, such as 14.8 GB.
                ViewThatFits(in: .horizontal) {
                    Text(readout ?? now)
                    Text((readout ?? now).components(separatedBy: readout == nil ? " of " : ",")[0])
                }
                .monospacedDigit().lineLimit(1)
            }
            VStack(spacing: 0) {
                Divider()
                TraceView(values: values, top: top, hovered: $hovered).frame(height: 78)
                Divider()
            }
            .accessibilityElement()
            .accessibilityLabel("\(name) over the last five minutes, now \(now)")
        }
        .raised()
    }

    private var readout: String? {
        guard let hovered, let value = sample(values, at: hovered) else { return nil }
        return "\(format(value)), \(ago(hovered))"
    }
}

/// "40 s ago", for a number of seconds that is zero or less.
func ago(_ x: Int) -> String { x >= 0 ? "now" : -x < 60 ? "\(-x) s ago" : "\(-x / 60) min \(-x % 60) s ago" }

struct KindSection: View {
    let app: AppInfo
    let kind: Kind
    let explain: Bool
    @State private var showAll = false

    var body: some View {
        let rows = app.traffic?.rows.filter { $0.kind == kind } ?? []
        let bytes = rows.reduce(Bytes()) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(kind.color).frame(width: 10, height: 10)
                Text(kind.title).font(.headline).lineLimit(1)
                Spacer()
                Amounts(bytes: bytes)
            }
            .help(kind.explanation)
            if kind == .live && explain {
                Text(kind.explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.leading, 18)
            }
            ForEach(showAll ? rows : Array(rows.prefix(8))) { row in
                ConnectionRow(row: row, showApp: app.isWhole)
            }
            if rows.count > 8 {
                Button(showAll ? "Show fewer" : "Show \(rows.count - 8) more") { showAll.toggle() }
                    .buttonStyle(.link).padding(.leading, 18)
            }
        }
    }
}

struct ConnectionRow: View {
    let row: Row
    let showApp: Bool

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(row.kind.color).frame(width: 6, height: 6)
                .opacity(row.rate.total > 0 ? 1 : 0).padding(.horizontal, 2)
                .help("Passing data now")
            VStack(alignment: .leading, spacing: 1) {
                Text(row.remote).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Amounts(bytes: row.bytes).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .help(row.addresses.sorted().prefix(12).joined(separator: "\n"))
    }

    private var detail: String {
        var parts = [showApp && row.app != row.process ? "\(row.process) in \(row.app)" : row.process]
        if row.port > 0 { parts.append("port \(row.port)") }
        if row.viaVPN { parts.append("through your VPN") }
        if row.open > 1 { parts.append("\(row.open) connections") }
        if row.open == 0 { parts.append("closed") }
        return parts.joined(separator: ", ")
    }
}

/// The last five minutes, with downloads above the line and uploads below it.
struct HistoryChart: View {
    let history: [Bytes]
    /// The largest amounts that the scale has to fit.
    let peak: Bytes
    @Binding var hovered: Int?

    var body: some View {
        // The two halves share one scale, so a small upload looks small beside a big download.
        let down = Double(max(2000, peak.down)), up = Double(max(2000, peak.up))
        let height = 140.0, above = max(12, min(height - 12, height * down / (down + up)))
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 0) {
                    TraceView(values: history.map { Double($0.down) }, top: down, hovered: $hovered).frame(height: above)
                    Divider()
                    TraceView(values: history.map { Double($0.up) }, top: up, strength: 0.45, hovered: $hovered)
                        .scaleEffect(y: -1).frame(height: height - above)
                }
                VStack(alignment: .leading) {
                    Text("↓ " + speed(Int64(down) / Int64(Engine.interval)))
                    Spacer()
                    Text("↑ " + speed(Int64(up) / Int64(Engine.interval)))
                }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit().frame(width: 72, height: height, alignment: .leading)
            }
            HStack {
                if let hovered, let bytes = sample(history, at: hovered) {
                    Text("↓ \(speed(bytes.down / Int64(Engine.interval)))  ↑ \(speed(bytes.up / Int64(Engine.interval))), \(ago(hovered))").monospacedDigit()
                } else {
                    Text("5 min ago")
                    Spacer()
                    Text("now")
                }
            }
            .font(.caption).foregroundStyle(.secondary).padding(.trailing, 80)
        }
        .accessibilityElement()
        .accessibilityLabel("Traffic over the last five minutes")
    }
}
