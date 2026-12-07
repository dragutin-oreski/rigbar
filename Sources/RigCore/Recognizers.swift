import Foundation

/// Heavy development things RigBar knows by sight. Step 1 only names them; later steps attach
/// start/stop rules to the same kinds through the catalog.
public enum ResourceKind: Codable, Sendable, Hashable {
    case androidEmulator(avd: String?)
    case iosSimulator(udid: String?)
    case simulatorService
    case dockerDesktop
    case virtualMachine
    /// Gradle or Kotlin build daemon: stays alive after a build, often several GB.
    case buildDaemon(name: String)
    case server(program: String, ports: [UInt16])

    /// Machine-wide services (Docker Desktop, the simulator service, VMs): many processes merged into
    /// one row. A bundled client of theirs started by a session is not part of them.
    public var isHostService: Bool {
        switch self {
        case .dockerDesktop, .simulatorService, .virtualMachine: return true
        default: return false
        }
    }

    /// Stable id: the same thing gets the same id across samples.
    public var id: String {
        switch self {
        case .androidEmulator(let avd): return "android:\(avd ?? "?")"
        case .iosSimulator(let udid): return "ios-sim:\(udid ?? "?")"
        case .simulatorService: return "ios-sim-service"
        case .dockerDesktop: return "docker-desktop"
        case .virtualMachine: return "vm"
        case .buildDaemon(let name): return "build-daemon:\(name)"
        case .server(let program, let ports): return "server:\(program):\(ports.map(String.init).joined(separator: ","))"
        }
    }
}

public enum Recognizers {
    static let interpreterNames: Set<String> = ["node", "python", "python3", "ruby", "java", "deno", "bun", "php"]
    static let databaseNames: [String: String] = ["postgres": "PostgreSQL", "redis-server": "Redis",
                                                  "mysqld": "MySQL", "mongod": "MongoDB"]
    static let uuidPattern = try! NSRegularExpression(pattern: "/Devices/([0-9A-Fa-f-]{36})/")

    /// Kind of the process itself, without looking at its parents.
    public static func kind(of p: ProcessSample) -> ResourceKind? {
        let exe = p.executableName
        // Android only when the SDK's emulator layout or an AVD says so: Lima and other tools run
        // plain QEMU virtual machines with the same executable name.
        if p.path.contains("/emulator/qemu/") || (exe.hasPrefix("qemu-system") && avdName(p.args) != nil) {
            return .androidEmulator(avd: avdName(p.args))
        }
        if exe.hasPrefix("qemu-system") {
            return .virtualMachine
        }
        if exe == "launchd_sim" {
            return .iosSimulator(udid: simulatorUDID(p.args))
        }
        if p.path.contains("CoreSimulator") || p.path.contains("/Simulator.app/") || exe == "SimulatorTrampoline" {
            return .simulatorService
        }
        if p.path.contains("/Docker.app/") || exe.hasPrefix("com.docker.") {
            return .dockerDesktop
        }
        if p.path.contains("com.apple.Virtualization.VirtualMachine") {
            return .virtualMachine
        }
        if exe == "java", let daemon = buildDaemonName(p.args) {
            return .buildDaemon(name: daemon)
        }
        if !p.listeningPorts.isEmpty, !isInsideAppBundle(p.path), !isSystemPath(p.path) {
            return .server(program: serverProgram(p), ports: p.listeningPorts)
        }
        return nil
    }

    /// "Gradle" for GradleDaemon / gradle-daemon-main-*.jar, "Kotlin" for KotlinCompileDaemon.
    static func buildDaemonName(_ args: [String]) -> String? {
        for arg in args {
            if arg.contains("KotlinCompileDaemon") || arg.contains("kotlin-daemon") { return "Kotlin" }
            if arg.contains("GradleDaemon") || arg.contains("gradle-daemon") { return "Gradle" }
        }
        return nil
    }

    /// macOS's own daemons listen on ports too (rapportd, sharingd); they are not development servers.
    static func isSystemPath(_ path: String) -> Bool {
        ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"].contains { path.hasPrefix($0) }
    }

    /// `-avd Pixel_7` or `@Pixel_7`.
    static func avdName(_ args: [String]) -> String? {
        if let i = args.firstIndex(of: "-avd"), i + 1 < args.count { return sanitizedLabel(args[i + 1]) }
        if let at = args.dropFirst().first(where: { $0.hasPrefix("@") && $0.count > 1 }) { return sanitizedLabel(String(at.dropFirst())) }
        return nil
    }

    static func simulatorUDID(_ args: [String]) -> String? {
        for arg in args {
            let range = NSRange(arg.startIndex..., in: arg)
            if let match = uuidPattern.firstMatch(in: arg, range: range), let r = Range(match.range(at: 1), in: arg) {
                return String(arg[r]).uppercased()
            }
        }
        return nil
    }

    /// Tools a dev server is commonly run with. A server's label names one of these or just the
    /// interpreter: never a free-form argument, which could be a token or a URL.
    static let knownTools: Set<String> = [
        "vite", "next", "webpack", "webpack-dev-server", "nodemon", "ts-node", "tsx", "esbuild", "astro", "nuxt",
        "remix", "expo", "metro", "react-scripts", "storybook", "serve", "http-server", "json-server", "wrangler",
        "uvicorn", "gunicorn", "hypercorn", "daphne", "flask", "manage.py", "jupyter", "jupyter-lab", "jupyter_server",
        "notebook", "http.server", "celery", "huey_consumer", "streamlit", "mkdocs", "phoenix", "mlflow", "fastapi",
    ]

    /// "PostgreSQL", "node vite", "python3 manage.py", "python3 uvicorn", or the bare interpreter.
    static func serverProgram(_ p: ProcessSample) -> String {
        let exe = p.executableName
        if let db = databaseNames[exe] { return db }
        guard interpreterNames.contains(exe) || exe.hasPrefix("python") else { return sanitizedLabel(exe) }
        let interpreter = sanitizedLabel(exe)
        if let i = p.args.firstIndex(of: "-m"), i + 1 < p.args.count {
            let module = p.args[i + 1]
            let head = String(module.split(separator: ".").first ?? "")
            if knownTools.contains(module) { return "\(interpreter) \(module)" }
            if knownTools.contains(head) { return "\(interpreter) \(head)" }
            // With -m the module is the program; later arguments are its own options.
            return interpreter
        }
        for arg in p.args.dropFirst() where !arg.hasPrefix("-") {
            let parts = arg.split(separator: "/").map(String.init)
            guard var base = parts.last else { continue }
            if knownTools.contains(base) { return "\(interpreter) \(base)" }
            for ext in [".js", ".mjs", ".cjs"] where base.hasSuffix(ext) { base = String(base.dropLast(ext.count)) }
            if knownTools.contains(base) { return "\(interpreter) \(base)" }
            // node_modules/<tool>/bin/cli.js, node_modules/<tool>/dist/index.js
            if let nm = parts.lastIndex(of: "node_modules"), nm + 1 < parts.count, knownTools.contains(parts[nm + 1]) {
                return "\(interpreter) \(parts[nm + 1])"
            }
        }
        return interpreter
    }

    /// The Codex CLI: `codex` from npm or Homebrew, or the release download named after its
    /// platform (`codex-aarch64-apple-darwin`).
    public static func isCodexBinary(_ executableName: String) -> Bool {
        executableName == "codex" || (executableName.hasPrefix("codex-") && executableName.hasSuffix("-apple-darwin"))
    }

    /// A server label naming an interpreter plus a known tool ("node vite"), not a bare interpreter.
    public static func isKnownDevTool(_ program: String) -> Bool {
        let parts = program.split(separator: " ").map(String.init)
        return parts.count == 2 && knownTools.contains(parts[1])
    }

    /// Letters, digits and a few separators only, at most 40 characters: safe for menus and logs.
    public static func sanitizedLabel(_ value: String) -> String {
        let kept = value.filter { $0.isASCII && ($0.isLetter || $0.isNumber || " ._-:@+".contains($0)) }
        return String(kept.prefix(40))
    }

    /// "/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/…" → "/Applications/Google Chrome.app".
    public static func outermostAppBundle(_ path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }

    static func isInsideAppBundle(_ path: String) -> Bool {
        guard let bundle = outermostAppBundle(path) else { return false }
        // Claude Code's own binary lives in a claude.app wrapper; tools run by sessions are not apps.
        return !bundle.hasSuffix("/claude.app")
    }

    /// Each booted simulator gets its own drawing helpers (SimMetalHost, SimRenderServer), started by
    /// launchd for CoreSimulator in the same second as the device's `launchd_sim`; macOS records no
    /// other link (seen 2 Dec 2026: 150–370 MB per device). Helper pid → its launchd_sim pid, only
    /// when exactly one simulator started within 3 seconds of it.
    public static func simulatorHelperOwners(_ procs: [Int32: ProcessSample]) -> [Int32: Int32] {
        let sims = procs.values.filter { $0.executableName == "launchd_sim" }
        var owners: [Int32: Int32] = [:]
        for p in procs.values where p.executableName == "SimMetalHost" || p.executableName == "SimRenderServer" {
            let close = sims.filter { abs($0.startTime - p.startTime) <= 3 }
            if close.count == 1 { owners[p.pid] = close[0].pid }
        }
        return owners
    }

    /// Simulator device names from CoreSimulator's device.plist files, for the UDIDs asked.
    public static func simulatorNames(udids: Set<String>, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String: String] {
        var names: [String: String] = [:]
        let devices = home.appendingPathComponent("Library/Developer/CoreSimulator/Devices")
        for udid in udids {
            let plist = devices.appendingPathComponent(udid).appendingPathComponent("device.plist")
            guard let data = try? Data(contentsOf: plist),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let name = dict["name"] as? String else { continue }
            names[udid] = sanitizedLabel(name)
        }
        return names
    }
}
