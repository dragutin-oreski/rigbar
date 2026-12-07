import Darwin
import Foundation

/// What clicking "Stop" does for one group. RigBar never stops anything by itself: an action runs
/// only after the user confirms it in the menu, and is checked again against a fresh read of the
/// process table just before it runs.
public enum StopAction: Equatable, Sendable {
    /// `xcrun simctl shutdown <udid>`: a clean shutdown of one simulator.
    case shutdownSimulator(udid: String)
    /// `xcrun simctl shutdown all`, then quit the Simulator app.
    case shutdownAllSimulators
    /// Quit the one running Docker Desktop app the normal way.
    case quitDockerDesktop
    /// Quit an app the normal way (it may ask to save first).
    case quitApp(bundlePath: String)
    /// SIGTERM to the resource's top process, which must still run `path`.
    case terminate(ProcessIdentity, path: String)

    /// Whether a stop that did not take may be forced (SIGKILL) after the grace period. Opt-in:
    /// apps (like macOS's Force Quit), Android emulators, build daemons, and servers run by a known
    /// dev tool ("node vite", "python3 manage.py"). Never databases, simulators, Docker Desktop, or a
    /// program RigBar cannot name: killing those can leave state behind.
    public func canForce(_ g: Group) -> Bool {
        switch self {
        case .quitApp: return true
        case .terminate:
            switch g.resourceKind {
            case .androidEmulator?, .buildDaemon?: return true
            case .server(let program, _)?: return Recognizers.isKnownDevTool(program)
            default: return false
            }
        case .shutdownSimulator, .shutdownAllSimulators, .quitDockerDesktop: return false
        }
    }
}

public enum StopPlanner {
    /// nil: no stop offered: agent sessions, apps an agent session runs inside (a terminal, the
    /// Claude app), a VM RigBar cannot name, the adb server (the USB phone needs it), small "other"
    /// processes, macOS's own apps.
    public static func plan(for g: Group, processes: [Int32: ProcessSample]) -> StopAction? {
        switch g.kind {
        case .session, .other:
            return nil
        case .app:
            guard g.id.hasPrefix("app:") else { return nil }
            let bundle = String(g.id.dropFirst(4))
            guard isQuittableApp(bundle), !hostsAgents(bundle: bundle, processes: processes) else { return nil }
            return .quitApp(bundlePath: bundle)
        case .resource:
            guard let kind = g.resourceKind else { return nil }
            switch kind {
            case .iosSimulator(let udid):
                guard let udid, isUDID(udid) else { return nil }
                return .shutdownSimulator(udid: udid)
            case .simulatorService:
                return .shutdownAllSimulators
            case .dockerDesktop:
                return .quitDockerDesktop
            case .virtualMachine:
                return nil
            case .server(let program, _) where program == "adb":
                return nil
            case .androidEmulator, .buildDaemon, .server:
                guard let root = g.root, let p = processes[root.pid], p.identity == root, isSignalTarget(p),
                      !hostsAgents(below: root, processes: processes) else { return nil }
                return .terminate(root, path: p.path)
            }
        }
    }

    /// Re-checks a confirmed action against a fresh process table: the target is still the same
    /// program, is still the same kind of resource (a server still listens on the same ports), is not
    /// an agent, and no agent session has started inside the app since.
    public static func stillValid(_ action: StopAction, group g: Group, processes: [Int32: ProcessSample]) -> Bool {
        switch action {
        case .terminate(let identity, let path):
            guard let p = processes[identity.pid] else { return false }
            return p.identity == identity && p.path == path && isSignalTarget(p) && Recognizers.kind(of: p) == g.resourceKind
                && !hostsAgents(below: identity, processes: processes)
        case .quitApp(let bundle):
            return !hostsAgents(bundle: bundle, processes: processes)
        case .shutdownSimulator, .shutdownAllSimulators, .quitDockerDesktop:
            return true
        }
    }

    /// What the user should know before confirming, in one or two sentences.
    public static func warning(for g: Group, action: StopAction, force: Bool = false) -> String {
        if force {
            return "Force stop ends it at once, without letting it save or clean up: unsaved work in it is lost."
        }
        var text: String
        switch action {
        case .shutdownSimulator: text = "A session testing on this simulator will have to boot it again."
        case .shutdownAllSimulators: text = "Shuts down every simulator and quits the Simulator app."
        case .quitDockerDesktop:
            let names = (g.containers ?? []).prefix(6).map(\.name)
            text = "Quits Docker Desktop: every container stops" + (names.isEmpty ? "" : " (\(names.joined(separator: ", ")))")
                + ", with anything running inside one (RigBar cannot see inside containers). Containers without a restart "
                + "policy stay stopped when Docker starts again. Local databases keep their data on disk."
        case .quitApp: text = "The app may ask to save first."
        case .terminate:
            switch g.resourceKind {
            case .androidEmulator?: text = "A test running on this emulator will fail."
            case .buildDaemon?: text = "A build running now fails; the next build starts a new daemon (slower first build)."
            case .server(let program, let ports)?:
                text = "Whatever uses " + ports.prefix(3).map { ":\($0)" }.joined(separator: " ") + " loses it."
                if Recognizers.databaseNames.values.contains(program) {
                    text += " \(program) first waits for open connections to close, so it can take a while."
                }
            default: text = "The process gets a normal stop request."
            }
        }
        if let o = g.owner, o.state == .working {
            text += " \(o.label) is working right now."
        }
        return text
    }

    /// A canonical UUID: 8-4-4-4-12 hex digits.
    static func isUDID(_ s: String) -> Bool {
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [8, 4, 4, 4, 12] && parts.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    /// Not macOS's own apps (Finder, Dock and the like live under /System) and not RigBar itself.
    static func isQuittableApp(_ bundle: String) -> Bool {
        !bundle.hasPrefix("/System/") && !bundle.hasPrefix("/Library/Apple/") && !bundle.hasSuffix("/RigBar.app")
    }

    /// Never a Claude or Codex process, launchd, or RigBar itself.
    static func isSignalTarget(_ p: ProcessSample) -> Bool {
        p.pid > 1 && p.pid != getpid() && !isAgent(p)
    }

    public static func isAgent(_ p: ProcessSample) -> Bool {
        SessionRecords.looksLikeClaude(p) || Recognizers.isCodexBinary(p.executableName)
    }

    /// Whether stopping would end an agent session running inside the target: under the app, or
    /// below the process (`claude` started in a Jupyter terminal dies with the Jupyter server).
    /// Used for the force step too, where the target may already have closed its ports.
    public static func endsAgent(_ action: StopAction, processes: [Int32: ProcessSample]) -> Bool {
        switch action {
        case .quitApp(let bundle): return hostsAgents(bundle: bundle, processes: processes)
        case .terminate(let identity, _): return hostsAgents(below: identity, processes: processes)
        case .shutdownSimulator, .shutdownAllSimulators, .quitDockerDesktop: return false
        }
    }

    /// Whether a Claude or Codex process has `root` among its ancestors.
    public static func hostsAgents(below root: ProcessIdentity, processes: [Int32: ProcessSample]) -> Bool {
        guard processes[root.pid]?.identity == root else { return false }
        let tree = ProcessTree(processes)
        return processes.values.contains { isAgent($0) && tree.ancestors(of: $0.pid).contains(root.pid) }
    }

    /// Whether any Claude or Codex process runs inside the app (has a process of the bundle among
    /// its ancestors): quitting it would end that session.
    public static func hostsAgents(bundle: String, processes: [Int32: ProcessSample]) -> Bool {
        let tree = ProcessTree(processes)
        let prefix = bundle + "/"
        return processes.values.contains { p in
            isAgent(p) && ([p.pid] + tree.ancestors(of: p.pid)).contains { processes[$0]?.path.hasPrefix(prefix) == true }
        }
    }
}

public enum ProcessSignaller {
    public enum Outcome: Equatable, Sendable {
        case sent
        /// The process had already ended, or its pid now runs something else.
        case gone
        case refused(String)
    }

    /// Sends `signal` only if `identity` is still the same process (a pid can be reused), owned by
    /// this user, and, when `path` is given, still runs that executable (`exec` keeps pid and start
    /// time). A pid reused in the microseconds between this check and `kill` is a known limit.
    public static func send(_ signal: Int32, to identity: ProcessIdentity, path: String? = nil) -> Outcome {
        guard identity.pid > 1, identity.pid != getpid() else { return .refused("RigBar does not stop this process") }
        guard isAlive(identity, path: path) else { return .gone }
        if kill(identity.pid, signal) == 0 { return .sent }
        return errno == ESRCH ? .gone : .refused(String(cString: strerror(errno)))
    }

    public static func isAlive(_ identity: ProcessIdentity, path: String? = nil) -> Bool {
        guard let bsd = SystemProbe.bsdInfo(identity.pid), bsd.pbi_uid == getuid() else { return false }
        let start = Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1_000_000
        guard abs(start - identity.startTime) < 0.000_01 else { return false }
        if let path { return SystemProbe.executablePath(identity.pid) == path }
        return true
    }

    /// Identity of a live pid, for apps found through AppKit.
    public static func identity(of pid: Int32) -> (ProcessIdentity, String)? {
        guard let bsd = SystemProbe.bsdInfo(pid), bsd.pbi_uid == getuid(), let path = SystemProbe.executablePath(pid) else { return nil }
        return (ProcessIdentity(pid: pid, startTime: Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1_000_000), path)
    }
}

public enum CommandRunner {
    /// Runs a fixed program with fixed arguments (no shell) and returns its exit status and the
    /// first line of its error output.
    public static func run(_ path: String, _ args: [String], timeout: TimeInterval = 60) -> (status: Int32, error: String?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if process.isRunning { process.terminate(); return (-1, "timed out") }
        let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
        let first = String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init)
        return (process.terminationStatus, first)
    }
}
