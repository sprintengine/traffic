import Foundation
import IOKit

/// GPU use, read from the graphics driver's own counters. Apple doesn't document
/// these, so a missing value counts as nothing rather than as an error.
enum GPU {
    /// The seconds of GPU time that each process has used, and how busy the whole GPU is.
    static func read() -> (seconds: [Int32: Double], whole: Double) {
        var seconds: [Int32: Double] = [:], whole = 0.0
        var drivers: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &drivers) == KERN_SUCCESS else { return (seconds, whole) }
        defer { IOObjectRelease(drivers) }
        while case let driver = IOIteratorNext(drivers), driver != 0 {
            defer { IOObjectRelease(driver) }
            let statistics = property(driver, "PerformanceStatistics") as? [String: Any]
            whole = max(whole, ((statistics?["Device Utilization %"] as? NSNumber)?.doubleValue ?? 0) / 100)
            var clients: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(driver, kIOServicePlane, &clients) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(clients) }
            while case let client = IOIteratorNext(clients), client != 0 {
                defer { IOObjectRelease(client) }
                // The owner reads "pid 733, Name".
                guard let owner = property(client, "IOUserClientCreator") as? String,
                      let pid = Int32(owner.dropFirst(4).prefix(while: \.isNumber)),
                      let usage = property(client, "AppUsage") as? [[String: Any]] else { continue }
                let nanoseconds = usage.reduce(0.0) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.doubleValue ?? 0) }
                seconds[pid, default: 0] += nanoseconds / 1e9
            }
        }
        return (seconds, min(1, whole))
    }

    private static func property(_ entry: io_registry_entry_t, _ name: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
