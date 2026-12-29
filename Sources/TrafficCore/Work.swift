import Foundation

/// One thing that a process is busy with, as a share of the whole Mac's processor.
public struct Work: Codable, Sendable, Equatable {
    public let name: String
    public let cpu: Double
}

enum Threads {
    /// What a thread's name says about its work, in plain words.
    static func purpose(_ name: String) -> String {
        let known: [(String, String)] = [
            ("CrRendererMain", "running its code"), ("DedicatedWorker", "running its code"), ("ServiceWorker", "running its code"),
            ("Compositor", "drawing"), ("CrGpuMain", "drawing"), ("VizCompositor", "drawing"), ("Raster", "drawing"),
            ("CrBrowserMain", "running the app itself"), ("Audio", "sound and video"), ("Media", "sound and video"),
            ("com.apple.audio", "sound and video"), ("caulk", "sound and video"),
            ("ThreadPool", "background tasks"), ("V8", "background tasks"), ("JIT", "background tasks"), ("Heap", "background tasks"),
            ("Chrome_", "passing messages"), ("com.apple.NSURLConnection", "using the network"), ("com.apple.CFSocket", "using the network"),
        ]
        return known.first { name.hasPrefix($0.0) }?.1 ?? "other work"
    }

    /// Splits a process's processor use by what its threads do. Only your own processes can be read.
    static func work(of pid: Int32, cpu: Double) -> [Work] {
        var ids = [UInt64](repeating: 0, count: 1024)
        let size = proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, &ids, Int32(ids.count * 8))
        guard size > 0 else { return [] }
        var use: [String: Double] = [:]
        for id in ids[0..<Int(size) / 8] {
            var info = proc_threadinfo()
            guard proc_pidinfo(pid, PROC_PIDTHREADINFO, id, &info, Int32(MemoryLayout<proc_threadinfo>.size)) > 0, info.pth_cpu_usage > 0 else { continue }
            let name = withUnsafeBytes(of: info.pth_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            use[purpose(name), default: 0] += Double(info.pth_cpu_usage)
        }
        return split(use, cpu: cpu)
    }

    static func split(_ use: [String: Double], cpu: Double) -> [Work] {
        let total = use.values.reduce(0, +)
        // Nothing is learned from a process whose threads have no useful names.
        guard total > 0, use.keys.contains(where: { $0 != "other work" }) else { return [] }
        return use.filter { $0.value / total >= 0.05 && $0.value / total * cpu >= 0.0005 }
            .map { Work(name: $0.key, cpu: $0.value / total * cpu) }
            .sorted { ($0.cpu, $1.name) > ($1.cpu, $0.name) }
    }

    static func started(_ pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec))
    }
}
