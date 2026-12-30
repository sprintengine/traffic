import Foundation

public struct Disk: Codable, Sendable, Equatable {
    public let name: String
    public let free: Int64
    public let total: Int64

    /// Where the Mac's own disk is attached, without the part that belongs to macOS.
    static let own = "/System/Volumes/Data"

    /// The Mac's own disk, and attached disks that can be written to. This reads the
    /// system's list of disks without opening any of them.
    static func all() -> [(disk: Disk, place: String)] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&list, MNT_NOWAIT)
        guard count > 0, let list else { return [] }
        return (0..<Int(count)).compactMap { i in
            var disk = list[i]
            let path = withUnsafeBytes(of: &disk.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard path == own || path.hasPrefix("/Volumes/"), disk.f_flags & UInt32(MNT_LOCAL) != 0, disk.f_flags & UInt32(MNT_RDONLY) == 0 else { return nil }
            return (Disk(name: path == own ? "Disk" : (path as NSString).lastPathComponent,
                         free: Int64(disk.f_bavail) * Int64(disk.f_bsize), total: Int64(disk.f_blocks) * Int64(disk.f_bsize)), path)
        }.sorted { ($0.0.name == "Disk" ? 0 : 1, $0.0.name) < ($1.0.name == "Disk" ? 0 : 1, $1.0.name) }
    }

    static func places() -> [String: String] { Dictionary(all().map { ($0.disk.name, $0.place) }) { a, _ in a } }
}

/// How a machine is doing, apart from what its apps use.
public struct Health: Codable, Sendable, Equatable {
    public var system: String
    /// Seconds since it started.
    public var uptime: Double
    public var swapUsed: Int64
    public var disks: [Disk]
    public var lowOnMemory: Bool
    public var hot: Bool
    /// Whether this machine can say what is on its disks. Linux, Windows and older copies of Traffic can't.
    public var measuresDisks: Bool?
    /// The top speed of the fan in turns per minute, when it is known.
    public var fanTop: Double?

    static func ofThisMac() -> Health {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var boot = timeval(), size = MemoryLayout<timeval>.size
        sysctlbyname("kern.boottime", &boot, &size, nil, 0)
        var swap = xsw_usage()
        size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        var pressure: Int32 = 1
        size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0)
        let heat = ProcessInfo.processInfo.thermalState
        return Health(system: "macOS \(version.majorVersion).\(version.minorVersion)", uptime: Date().timeIntervalSince1970 - Double(boot.tv_sec),
                      swapUsed: Int64(swap.xsu_used), disks: Disk.all().map(\.disk), lowOnMemory: pressure > 1, hot: heat == .serious || heat == .critical,
                      measuresDisks: true)
    }
}
