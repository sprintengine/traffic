import AppKit

/// The app that a process belongs to, and what to call the process inside it.
struct Owner {
    var app: String
    var bundlePath: String?
    var label: String
    /// What this process does inside a browser-style app, when it says so.
    var role: String?
}

enum Owners {
    private typealias Responsible = @convention(c) (pid_t) -> pid_t
    /// The same lookup that Activity Monitor uses. It ties an ssh to its terminal,
    /// and Safari's shared network process to Safari.
    private static let responsible: Responsible? = {
        let handle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        return dlsym(handle, "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: Responsible.self) }
    }()

    static func find(pid: Int32, name: String) -> Owner {
        let path = path(of: pid) ?? ""
        var name = name
        if path.isEmpty {
            // A program that was deleted while it runs has no path, but still has a name.
            var short = [CChar](repeating: 0, count: 256)
            if proc_name(pid, &short, 256) > 0 { name = String(cString: short) }
        }
        var label = label(name: path.isEmpty ? name : (path as NSString).lastPathComponent, pid: pid)
        // These are named like "com.example.app.network-extension".
        if path.contains(".systemextension/"), let last = label.split(separator: ".").last { label = String(last) }
        let parent = responsible?(pid) ?? -1
        let ownerPath = parent > 0 && parent != pid ? Owners.path(of: parent) ?? path : path
        var owner = group(path: ownerPath, name: name)
        owner.label = label
        owner.role = role(name: path.isEmpty ? name : (path as NSString).lastPathComponent, arguments: arguments(of: pid))
        return owner
    }

    /// Browser-style apps give each process a job, and name it in the process's arguments.
    static func role(name: String, arguments: [String]) -> String? {
        switch name {
        case "com.apple.WebKit.WebContent": return "Windows and tabs"
        case "com.apple.WebKit.GPU": return "Drawing"
        case "com.apple.WebKit.Networking": return "Network"
        default: break
        }
        func value(_ option: String) -> String? {
            arguments.first { $0.hasPrefix(option + "=") }.map { String($0.dropFirst(option.count + 1)) }
        }
        switch value("--type") {
        case "renderer": return arguments.contains("--extension-process") ? "Extensions" : "Windows and tabs"
        case "gpu-process": return "Drawing"
        case "utility":
            let job = value("--utility-sub-type") ?? ""
            if job.hasPrefix("network.") { return "Network" }
            if job.hasPrefix("audio.") || job.hasPrefix("video_capture.") { return "Sound and video" }
            if job.hasPrefix("storage.") { return "Storage" }
            if job.hasPrefix("node.") { return "Background code" }
            return "Helpers"
        default: return nil
        }
    }

    static func group(path: String, name: String) -> Owner {
        let file = path.isEmpty ? name : (path as NSString).lastPathComponent
        if file.hasPrefix("sshd") { return Owner(app: "SSH into this Mac", label: file) }
        if file.hasPrefix("screensharing") { return Owner(app: "Screen sharing into this Mac", label: file) }
        if path.hasPrefix("/Library/SystemExtensions/"), let app = appForExtension(path) {
            return Owner(app: appName(app), bundlePath: app, label: file)
        }
        let system = ["/System/Library/", "/Library/Apple/", "/usr/libexec/", "/usr/sbin/", "/sbin/"]
        if system.contains(where: path.hasPrefix) { return Owner(app: "macOS", label: file) }
        if let end = path.range(of: ".app/") {
            let app = String(path[..<end.lowerBound]) + ".app"
            return Owner(app: appName(app), bundlePath: app, label: file)
        }
        return Owner(app: file, label: file)
    }

    private static func appName(_ path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    /// "com.example.app.extension" belongs to the installed app "com.example.app".
    private static func appForExtension(_ path: String) -> String? {
        guard let part = path.split(separator: "/").first(where: { $0.hasSuffix(".systemextension") }) else { return nil }
        var id = part.split(separator: ".").dropLast()
        while id.count > 2 {
            id = id.dropLast()
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id.joined(separator: ".")) { return url.path }
        }
        return nil
    }

    private static func path(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    private static func label(name: String, pid: Int32) -> String {
        label(name: name, arguments: arguments(of: pid))
    }

    /// Adds the ssh destination or the script name. The rest of the command line is
    /// left out, because it can hold passwords and tokens.
    static func label(name: String, arguments: [String]) -> String {
        let args = Array(arguments.dropFirst())
        let lower = name.lowercased()
        if lower == "ssh" {
            let takesValue = Set("BbcDEeFIiJLlmOoPpQRSWw")
            var i = 0
            while i < args.count {
                let a = args[i]
                // A shared background ssh rewrites its arguments, which leaves blanks.
                if a.isEmpty { return name }
                if !a.hasPrefix("-") { return "ssh \(a)" }
                if let last = a.last, a.count >= 2,
                   let first = a.dropFirst().firstIndex(where: takesValue.contains), a[first...].count == 1, takesValue.contains(last) { i += 1 }
                i += 1
            }
            return name
        }
        guard ["node", "python", "ruby", "bun", "deno", "java", "php", "perl"].contains(where: lower.hasPrefix) else { return name }
        if let m = args.firstIndex(of: "-m"), m + 1 < args.count, !args[..<m].contains(where: { !$0.hasPrefix("-") }) {
            return "\(name) \(args[m + 1])"
        }
        guard let first = args.first, !first.hasPrefix("-") else { return name }
        return "\(name) \((first as NSString).lastPathComponent)"
    }

    private static func arguments(of pid: Int32) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &data, &size, nil, 0) == 0, size > 4 else { return [] }
        let count = Int(data.withUnsafeBytes { $0.load(as: Int32.self) })
        // Layout: argument count, program path, padding, then each argument, then the environment.
        var i = 4
        while i < size, data[i] != 0 { i += 1 }
        while i < size, data[i] == 0 { i += 1 }
        return data[i..<max(i, size)].split(separator: 0, maxSplits: count, omittingEmptySubsequences: false)
            .prefix(count).map { String(decoding: $0, as: UTF8.self) }
    }
}
