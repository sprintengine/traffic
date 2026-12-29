import Foundation

/// Asks what is in one folder of a drive. The answer comes from a measurement of the whole
/// drive, which starts with the first question about it.
public struct DiskRequest: Codable, Sendable, Equatable {
    /// The drive's name, as in `Disk`.
    public var drive: String
    /// The names of the folders that lead there. Empty for the drive itself.
    public var path: [String]
    /// Measures the drive afresh.
    public var again: Bool

    public init(drive: String, path: [String] = [], again: Bool = false) { self.drive = drive; self.path = path; self.again = again }
}

/// The largest things in one folder.
public struct DiskPage: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Equatable, Identifiable {
        public var id: String { name }
        public let name: String
        public let bytes: Int64
        public let isFolder: Bool
    }

    public var drive: String
    public var path: [String]
    /// Where it is on the machine, for Finder or a terminal.
    public var place = ""
    public var bytes: Int64 = 0
    public var items: [Item] = []
    /// What everything too small to list adds up to.
    public var smaller: Int64 = 0
    /// How many files and folders have been measured on the drive so far.
    public var measured = 0
    /// Folders on the drive that couldn't be opened.
    public var closed = 0
    public var finished: Date?
    public var access = Access.given

    /// Whether macOS lets Traffic look inside the drives.
    public enum Access: String, Codable, Sendable {
        case given, missing
        /// Read over SSH, where the permission that Traffic has doesn't count.
        case missingOverSSH
    }
}

/// Measures the folders on a drive, with the results so far available at any time.
///
/// Only folders and files of at least `least` bytes are kept, so that a drive with millions of
/// files takes little memory. The rest are added up.
final class DiskScan: @unchecked Sendable {
    private final class Folder {
        let name: String
        let parent: Folder?
        var bytes: Int64 = 0, smaller: Int64 = 0
        var folders: [String: Folder] = [:]
        var files: [(name: String, bytes: Int64)] = []
        /// Itself while it is being read, and each folder inside that isn't finished.
        var waiting = 1
        init(_ name: String, in parent: Folder?) { self.name = name; self.parent = parent }

        var path: [String] {
            var names: [String] = [], folder = self
            while let parent = folder.parent { names.append(folder.name); folder = parent }
            return names.reversed()
        }
    }

    private struct Found {
        var folders: [String] = [], files: [(name: String, bytes: Int64)] = [], smaller: Int64 = 0, bytes: Int64 = 0, count = 0
    }

    let root: String
    private let least: Int64
    private let top = Folder("", in: nil)
    private let state = NSCondition()
    /// The last one in is measured first, which finishes deep folders early and keeps this short.
    private var queue: [Folder]
    private var measured = 0, closed = 0, finished: Date?, stopped = false
    private let links = NSLock()
    /// Files with several names, which take up space only once.
    private var linked: Set<UInt64> = []

    init(root: String, least: Int64 = 10_000_000) { self.root = root; self.least = least; queue = [top] }

    func start(threads: Int = 4) {
        for _ in 0..<threads {
            let thread = Thread { [self] in work() }
            // Other programs get the processor and the drive first.
            thread.qualityOfService = .utility
            thread.start()
        }
    }

    func stop() {
        state.withLock {
            stopped = true
            queue = []
            // Folders and the folders inside them hold on to each other, so they are let go here.
            top.folders = [:]
            state.broadcast()
        }
    }

    /// Waits until everything is measured.
    func wait() { state.withLock { while finished == nil, !stopped { state.wait() } } }

    private func work() {
        // Files that are only in iCloud stay there.
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_UTILITY)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 17, alignment: 8)
        defer { buffer.deallocate() }
        while true {
            state.lock()
            while queue.isEmpty, finished == nil, !stopped { state.wait() }
            guard !stopped, let folder = queue.popLast() else { state.unlock(); return }
            state.unlock()
            let found = autoreleasepool { read(folder.path, buffer) }
            state.withLock { add(found, to: folder) }
        }
    }

    private func add(_ found: Found?, to folder: Folder) {
        guard !stopped else { return }
        if let found {
            measured += found.count
            folder.files = found.files
            folder.smaller += found.smaller
            for name in found.folders {
                let inner = Folder(name, in: folder)
                folder.folders[name] = inner
                queue.append(inner)
            }
            folder.waiting += found.folders.count
            var above: Folder? = folder
            while let f = above { f.bytes += found.bytes; above = f.parent }
            if !found.folders.isEmpty { state.broadcast() }
        } else {
            closed += 1
        }
        var done: Folder? = folder
        while let f = done {
            f.waiting -= 1
            guard f.waiting == 0 else { return }
            guard let parent = f.parent else {
                finished = Date()
                links.withLock { linked = [] }
                state.broadcast()
                return
            }
            if f.bytes < least {
                parent.folders[f.name] = nil
                parent.smaller += f.bytes
            }
            done = parent
        }
    }

    /// Reads one folder, or gives nothing when it can't be opened.
    private func read(_ path: [String], _ buffer: UnsafeMutableRawBufferPointer) -> Found? {
        let fd = open(([root] + path).joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // One call gives the sizes of many files, which is several times faster than asking for each.
        var wanted = attrlist()
        wanted.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        wanted.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_FILEID) | attrgroup_t(ATTR_CMN_ERROR)
        wanted.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        wanted.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)
        var found = Found()
        while true {
            let count = getattrlistbulk(fd, &wanted, buffer.baseAddress!, buffer.count, 0)
            if count < 0 { return found.count > 0 ? found : nil }
            if count == 0 { return found }
            var entry = UnsafeRawPointer(buffer.baseAddress!)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                take(entry, &found)
                entry += length
            }
        }
    }

    /// The values come in a fixed order, and only those that `has` lists are there.
    private func take(_ entry: UnsafeRawPointer, _ found: inout Found) {
        var at = entry + 4
        func next<T: BitwiseCopyable>(_ type: T.Type) -> T { defer { at += MemoryLayout<T>.size }; return at.loadUnaligned(as: type) }
        let has = next(attribute_set_t.self)
        func common(_ bit: some BinaryInteger) -> Bool { has.commonattr & attrgroup_t(truncatingIfNeeded: bit) != 0 }
        if common(ATTR_CMN_ERROR), next(UInt32.self) != 0 { return }
        guard common(ATTR_CMN_NAME) else { return }
        let start = at, reference = next(attrreference_t.self)
        let name = String(cString: (start + Int(reference.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
        let type = common(ATTR_CMN_OBJTYPE) ? next(UInt32.self) : 0
        let id = common(ATTR_CMN_FILEID) ? next(UInt64.self) : 0
        found.count += 1
        if type == VDIR.rawValue {
            // Another drive that is attached inside this one isn't part of it.
            let mount = has.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0 ? next(UInt32.self) : 0
            if mount == 0 { found.folders.append(name) }
            return
        }
        let names = has.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 ? next(UInt32.self) : 1
        let bytes = has.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 ? next(Int64.self) : 0
        if names > 1, !links.withLock({ linked.insert(id).inserted }) { return }
        found.bytes += bytes
        if bytes >= least { found.files.append((name, bytes)) } else { found.smaller += bytes }
    }

    /// What is known so far about one folder. A folder that has gone or is small has nothing in it.
    func page(drive: String, path: [String], most: Int = 200) -> DiskPage {
        state.lock(); defer { state.unlock() }
        var page = DiskPage(drive: drive, path: path, measured: measured, closed: closed, finished: finished)
        // The Mac's own disk is attached in a hidden place, but its folders are known by their usual paths.
        page.place = "/" + ((root == Disk.own ? [] : [String(root.drop { $0 == "/" })]) + path).joined(separator: "/")
        var folder: Folder? = top
        for name in path { folder = folder?.folders[name] }
        guard let folder else { return page }
        let items = folder.folders.values.map { DiskPage.Item(name: $0.name, bytes: $0.bytes, isFolder: true) }
            + folder.files.map { DiskPage.Item(name: $0.name, bytes: $0.bytes, isFolder: false) }
        let sorted = items.filter { $0.bytes >= least }.sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
        page.items = Array(sorted.prefix(most))
        page.bytes = folder.bytes
        page.smaller = folder.bytes - page.items.reduce(0) { $0 + $1.bytes }
        return page
    }
}

/// Answers questions about the drives of this Mac.
final class DiskWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var scans: [String: DiskScan] = [:]
    private let overSSH: Bool

    init(overSSH: Bool = false) { self.overSSH = overSSH }

    /// Forgets the drives that are gone. The next one with the same name can be another drive.
    func keep(_ drives: [Disk]) {
        lock.withLock {
            for (name, scan) in scans where !drives.contains(where: { $0.name == name }) {
                scan.stop()
                scans[name] = nil
            }
        }
    }

    func page(_ request: DiskRequest) -> DiskPage? {
        // Only a drive that is listed can be measured, whatever another machine asks for.
        guard let place = Disk.places()[request.drive] else { return nil }
        guard DiskWatch.isAllowed else {
            var page = DiskPage(drive: request.drive, path: request.path)
            page.access = overSSH ? .missingOverSSH : .missing
            return page
        }
        let scan = lock.withLock { () -> DiskScan in
            if !request.again, let scan = scans[request.drive] { return scan }
            scans[request.drive]?.stop()
            let scan = DiskScan(root: place)
            scans[request.drive] = scan
            scan.start()
            return scan
        }
        return scan.page(drive: request.drive, path: request.path)
    }

    /// Whether Traffic has Full Disk Access. Without it, macOS would show a pop-up for one folder
    /// after another, and on a Mac that nobody is looking at, those stay open. Only programs with
    /// that access can open this file, and trying never shows a pop-up.
    static var isAllowed: Bool {
        let fd = open(NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_CLOEXEC)
        if fd >= 0 { close(fd) }
        return fd >= 0
    }
}

/// `traffic-log disk FOLDER`: the largest things in a folder, as JSON.
enum DiskCommand {
    struct ItemOut: Encodable { let name: String, bytes: Int64, folder: Bool }
    struct Out: Encodable { let path: String, bytes: Int64, measured, not_opened: Int, items: [ItemOut], smaller_bytes: Int64 }

    static func main(_ folder: String) {
        guard let real = realpath(folder, nil) else {
            FileHandle.standardError.write(Data("\(folder) can't be found.\n".utf8)); exit(2)
        }
        defer { free(real) }
        let path = String(cString: real), scan = DiskScan(root: path == "/" ? Disk.own : path)
        scan.start()
        scan.wait()
        let page = scan.page(drive: "", path: []), encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let out = Out(path: path, bytes: page.bytes, measured: page.measured, not_opened: page.closed,
                      items: page.items.map { ItemOut(name: $0.name, bytes: $0.bytes, folder: $0.isFolder) }, smaller_bytes: page.smaller)
        print(String(decoding: try! encoder.encode(out), as: UTF8.self))
    }
}
