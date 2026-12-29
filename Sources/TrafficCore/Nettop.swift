import Foundation

/// Cuts nettop's output into samples.
///
/// A sample ends only when the next header arrives. A pause means nothing, because
/// nettop holds back the end of a sample until its output buffer fills up.
struct SampleReader {
    private var pending: [UInt8] = []
    private var lines: [String] = []

    mutating func read(_ bytes: some Sequence<UInt8>) -> [Sample] {
        var samples: [Sample] = []
        for byte in bytes {
            guard byte == 10 else { pending.append(byte); continue }
            let line = String(decoding: pending, as: UTF8.self)
            pending.removeAll(keepingCapacity: true)
            if Sample.isHeader(line) {
                if !lines.isEmpty { samples.append(Sample(lines: lines)) }
                lines = []
            } else {
                lines.append(line)
            }
        }
        return samples
    }
}

/// Runs the system's `nettop` and hands over a sample every few seconds.
final class Nettop {
    private var process: Process?

    /// Blocks until nettop exits.
    func run(_ onSample: (Sample) -> Void) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = ["-L", "0", "-s", "\(Engine.interval)", "-n", "-x", "-c", "-J", Sample.columns]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        // An open pipe that nothing is written to. nettop reads its input for key presses,
        // and with an empty input it spins and uses a whole core.
        let input = Pipe()
        process.standardInput = input
        guard (try? process.run()) != nil else { return }
        self.process = process

        var reader = SampleReader()
        while case let data = pipe.fileHandleForReading.availableData, !data.isEmpty {
            autoreleasepool { reader.read(data).forEach(onSample) }
        }
        process.waitUntilExit()
        withExtendedLifetime(input) {}
    }

    func stop() { process?.terminate() }
}
