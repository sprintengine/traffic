import Foundation
import IOKit

/// The Mac's temperature and fan. Apple doesn't document these sensors, so everything is
/// looked up while running, and a value that can't be read is left out.
final class Sensors {
    private typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias Match = @convention(c) (CFTypeRef, CFDictionary) -> Int32
    private typealias Services = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias Property = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias Event = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias Value = @convention(c) (CFTypeRef, Int32) -> Double

    private var client: CFTypeRef?
    private var chip: [CFTypeRef] = []
    private var event: Event?, value: Value?
    private var controller: io_connect_t = 0

    init() {
        func find<T>(_ name: String, _: T.Type) -> T? {
            dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) }
        }
        if let create = find("IOHIDEventSystemClientCreate", Create.self), let match = find("IOHIDEventSystemClientSetMatching", Match.self),
           let services = find("IOHIDEventSystemClientCopyServices", Services.self), let property = find("IOHIDServiceClientCopyProperty", Property.self),
           let client = create(kCFAllocatorDefault)?.takeRetainedValue() {
            event = find("IOHIDServiceClientCopyEvent", Event.self)
            value = find("IOHIDEventGetFloatValue", Value.self)
            // Apple's own page of sensors, and the temperatures on it.
            _ = match(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
            self.client = client
            chip = (services(client)?.takeRetainedValue() as? [AnyObject] ?? []).filter {
                Sensors.isChip(property($0, "Product" as CFString)?.takeRetainedValue() as? String ?? "")
            }
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        if service != 0 {
            if IOServiceOpen(service, mach_task_self_, 0, &controller) != KERN_SUCCESS { controller = 0 }
            IOObjectRelease(service)
        }
    }

    deinit { if controller != 0 { IOServiceClose(controller) } }

    /// The sensors in the chip itself. The names differ between generations.
    static func isChip(_ name: String) -> Bool { name.contains("tdie") || name.contains("MTR Temp") }

    /// The hottest that makes sense. A sensor that is switched off gives a number such as -22.
    static func hottest(_ values: [Double]) -> Double? { values.filter { (1...125).contains($0) }.max() }

    /// The hottest part of the chip, in degrees Celsius.
    func temperature() -> Double? {
        guard let event, let value else { return nil }
        let kind: Int32 = 15
        return Sensors.hottest(chip.compactMap { event($0, Int64(kind), 0, 0).map { value($0.takeRetainedValue(), kind << 16) } })
    }

    /// The fastest fan: its share of its top speed, and that top speed in turns per minute.
    func fan() -> (share: Double, top: Double)? {
        guard let count = read("FNum")?.first, count > 0 else { return nil }
        return (0..<min(count, 10)).compactMap { i -> (share: Double, top: Double)? in
            guard let now = number("F\(i)Ac"), let top = number("F\(i)Mx"), top > 0 else { return nil }
            return (min(1, max(0, now / top)), top)
        }.max { $0.share < $1.share }
    }

    private func number(_ key: String) -> Double? {
        guard let bytes = read(key), bytes.count == 4 else { return nil }
        let number = bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
        return number.isFinite ? Double(number) : nil
    }

    /// Asks the controller for a value: first how long it is, then the value itself.
    private func read(_ key: String) -> [UInt8]? {
        guard controller != 0 else { return nil }
        // The controller's message is 80 bytes, with the length at 28, the result at 40, the command at 42 and the value at 48.
        func ask(_ command: UInt8, length: UInt32) -> [UInt8]? {
            var question = [UInt8](repeating: 0, count: 80), answer = question, size = answer.count
            question.withUnsafeMutableBytes {
                $0.storeBytes(of: key.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, as: UInt32.self)
                $0.storeBytes(of: length, toByteOffset: 28, as: UInt32.self)
                $0[42] = command
            }
            guard IOConnectCallStructMethod(controller, 2, question, question.count, &answer, &size) == KERN_SUCCESS, answer[40] == 0 else { return nil }
            return answer
        }
        guard let length = ask(9, length: 0)?.withUnsafeBytes({ $0.load(fromByteOffset: 28, as: UInt32.self) }), (1...32).contains(length),
              let answer = ask(5, length: length) else { return nil }
        return Array(answer[48..<48 + Int(length)])
    }
}
