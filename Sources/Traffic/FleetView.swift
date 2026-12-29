import SwiftUI
import TrafficCore

/// Every machine at a glance.
struct FleetView: View {
    @Environment(Model.self) private var model

    var body: some View {
        let online = model.machines.filter(\.online), offline = model.machines.filter { !$0.online }
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 460), spacing: 20, alignment: .top)], alignment: .leading, spacing: 20) {
                    ForEach(online) { machine in
                        Button { model.open(machine.id) } label: {
                            MachineCard(machine: machine, report: model.reports[machine.id])
                        }
                        .buttonStyle(.plain)
                    }
                }
                if !offline.isEmpty {
                    Text("\(offline.map(\.name).formatted()) \(offline.count == 1 ? "is" : "are") offline").foregroundStyle(.secondary)
                }
            }
            .padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct MachineCard: View {
    let machine: Machine
    let report: Report?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(machine.name).font(.title3.weight(.semibold)).lineLimit(1)
                if let health = report?.usage?.health {
                    Text("\(health.system), up \(duration(health.uptime))").foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let usage = report?.usage {
                let load = usage.everything.load
                Meter(name: "CPU", text: percent(load.cpu), share: load.cpu)
                if machine.system != .linux { Meter(name: "GPU", text: percent(load.gpu), share: load.gpu) }
                Meter(name: "Memory", text: "\(memory(load.memory)) of \(wholeSize(usage.totalMemory))",
                      share: Double(load.memory) / Double(max(1, usage.totalMemory)))
                ForEach(usage.health?.disks ?? [], id: \.name) { disk in
                    Meter(name: disk.name, text: "\(size(disk.free)) free", share: 1 - Double(disk.free) / Double(max(1, disk.total)))
                }
                HStack {
                    Text("Network")
                    Spacer()
                    Amounts(bytes: report?.traffic?.everything.rate ?? Bytes(), format: speed, width: 88).foregroundStyle(.secondary)
                }
                ForEach(report?.warnings ?? [], id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                }
            } else {
                Text(report?.problem ?? "Connecting…").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
    }

    private func duration(_ seconds: Double) -> String {
        let hours = Int(seconds) / 3600
        if hours >= 48 { return "\(hours / 24) days" }
        if hours >= 1 { return hours == 1 ? "1 hour" : "\(hours) hours" }
        return "\(max(1, Int(seconds) / 60)) min"
    }
}

struct Meter: View {
    let name: String
    let text: String
    let share: Double

    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Text(name).lineLimit(1)
                Spacer()
                Text(text).monospacedDigit().foregroundStyle(.secondary)
            }
            Capsule().fill(Color.primary.opacity(0.1)).frame(height: 6)
                .overlay(alignment: .leading) {
                    GeometryReader { g in
                        Capsule().fill(share > 0.9 ? Color.orange : Color.primary.opacity(0.5))
                            .frame(width: g.size.width * min(1, max(0, share)))
                    }
                }
        }
    }
}
