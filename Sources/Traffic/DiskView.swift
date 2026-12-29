import SwiftUI
import TrafficCore

/// The drives of a machine, in place of its apps.
struct DriveList: View {
    @Environment(Model.self) private var model

    var body: some View {
        let picked = Binding(get: { model.place?.drive }, set: { if let name = $0 { model.look(in: name) } })
        List(model.drives, id: \.name, selection: picked) { disk in
            Meter(name: disk.name, text: "\(size(disk.free)) free", share: 1 - Double(disk.free) / Double(max(1, disk.total)))
                .padding(.vertical, 6).tag(disk.name)
        }
    }
}

/// What takes up space in one folder of a drive, with the largest first.
struct DiskView: View {
    @Environment(Model.self) private var model
    let machine: Machine

    var body: some View {
        let page = model.page
        Group {
            if let page, page.access != .given {
                NeedsAccess(machine: machine, overSSH: page.access == .missingOverSSH)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let place = model.place { Trail(place: place, page: page, isHere: machine.id == Fleet.here) }
                        if let page { FolderCard(page: page, isHere: machine.id == Fleet.here) }
                    }
                    .padding(24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.ground)
        // The page fills in while the drive is measured.
        .task(id: model.place) { await model.followPlace() }
    }
}

/// The way to the open folder. Each step leads back to that folder.
private struct Trail: View {
    @Environment(Model.self) private var model
    let place: DiskRequest
    let page: DiskPage?
    let isHere: Bool

    var body: some View {
        HStack(spacing: 14) {
            // A long way shows only its last steps.
            ViewThatFits(in: .horizontal) {
                ForEach(0...place.path.count, id: \.self) { steps(from: $0) }
                HStack(spacing: 6) {
                    if !place.path.isEmpty { back }
                    Text(place.path.last ?? place.drive).fontWeight(.semibold).truncationMode(.middle)
                }
            }
            .font(.title2).lineLimit(1)
            Spacer(minLength: 0)
            if let page { Text(size(page.bytes)).font(.title2.weight(.semibold)).monospacedDigit().fixedSize() }
            if let page, let finished = page.finished {
                Button("Measure again", systemImage: "arrow.clockwise") { model.measureAgain() }
                    .labelStyle(.iconOnly).help("Measured at \(finished.formatted(date: .omitted, time: .shortened)). Click to measure again.")
                if isHere { Button("Show in Finder") { reveal(page.place) } }
            } else {
                ProgressView().controlSize(.small)
                if let page { Text("\(page.measured.formatted()) files so far").foregroundStyle(.secondary).monospacedDigit().fixedSize() }
            }
        }
    }

    /// Leads one folder up, where the steps to it don't all fit.
    private var back: some View {
        Button("Back", systemImage: "chevron.backward") { model.look(in: place.drive, Array(place.path.dropLast())) }
            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
    }

    private func steps(from first: Int) -> some View {
        HStack(spacing: 6) {
            if first > 0 { back }
            ForEach(first...place.path.count, id: \.self) { depth in
                if depth > first { Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
                let name = depth == 0 ? place.drive : place.path[depth - 1]
                if depth == place.path.count {
                    Text(name).fontWeight(.semibold)
                } else {
                    Button(name) { model.look(in: place.drive, Array(place.path.prefix(depth))) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize()
    }
}

private struct FolderCard: View {
    @Environment(Model.self) private var model
    let page: DiskPage
    let isHere: Bool

    var body: some View {
        let largest = Double(max(1, page.items.first?.bytes ?? 1))
        VStack(spacing: 2) {
            ForEach(page.items) { item in
                ItemRow(item: item, share: Double(item.bytes) / largest) {
                    if item.isFolder { model.look(in: page.drive, page.path + [item.name]) }
                }
                .contextMenu {
                    let path = (page.place == "/" ? "" : page.place) + "/" + item.name
                    if isHere { Button("Show in Finder") { reveal(path) } }
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(path, forType: .string)
                    }
                }
            }
            if page.smaller > 0 {
                HStack(spacing: 10) {
                    Color.clear.frame(width: 20, height: 1)
                    Text(page.items.isEmpty ? "Only small files and folders" : "Everything smaller")
                    Spacer()
                    Text(size(page.smaller)).monospacedDigit()
                    Color.clear.frame(width: 8, height: 1)
                }
                .foregroundStyle(.secondary).padding(.vertical, 7).padding(.horizontal, 8)
            }
            if page.path.isEmpty, page.finished != nil, page.closed > 0 {
                Text(page.closed == 1 ? "1 folder couldn't be opened, so it isn't counted." : "\(page.closed) folders couldn't be opened, so they aren't counted.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8).padding(.leading, 8)
            }
        }
        .raised()
    }
}

private struct ItemRow: View {
    let item: DiskPage.Item
    let share: Double
    let open: () -> Void
    @State private var pointed = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.isFolder ? "folder.fill" : "doc").foregroundStyle(.secondary).frame(width: 20)
            VStack(spacing: 5) {
                HStack {
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(size(item.bytes)).monospacedDigit().foregroundStyle(.secondary)
                }
                GeometryReader { g in
                    Capsule().fill(Color.primary.opacity(0.45)).frame(width: max(4, g.size.width * min(1, share)))
                }
                .frame(height: 6)
            }
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary).opacity(item.isFolder ? 1 : 0)
        }
        .padding(.vertical, 7).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(pointed && item.isFolder ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { pointed = $0 }
        .onTapGesture(perform: open)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(item.isFolder ? .isButton : [])
    }
}

/// Shown instead of letting macOS ask about one folder after another.
private struct NeedsAccess: View {
    let machine: Machine
    let overSSH: Bool

    var body: some View {
        VStack(spacing: 18) {
            if machine.id == Fleet.here {
                let app = Bundle.main.bundleURL
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 96, height: 96)
                    .onDrag { NSItemProvider(object: app as NSURL) }
                    .accessibilityLabel("Traffic")
                Text("Drag Traffic into Full Disk Access").font(.title2.weight(.semibold))
                Text("Then Traffic can show what is on your drives. macOS asks to reopen it first.").foregroundStyle(.secondary)
                Button("Open Full Disk Access") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                }
            } else {
                Image(systemName: "externaldrive").font(.system(size: 48)).foregroundStyle(.secondary)
                Text(overSSH ? "Open Traffic on \(machine.name) to see what is on its drives" : "Traffic needs Full Disk Access on \(machine.name)")
                    .font(.title2.weight(.semibold))
                if !overSSH { Text("Open Disk in Traffic on that Mac, and it shows you how.").foregroundStyle(.secondary) }
            }
        }
        .multilineTextAlignment(.center).padding(24)
    }
}

private func reveal(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
