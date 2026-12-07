import Foundation

/// A process is identified by its pid plus its start time: pids are reused, start times are not.
public struct ProcessIdentity: Hashable, Codable, Sendable {
    public var pid: Int32
    public var startTime: Double

    public init(pid: Int32, startTime: Double) {
        self.pid = pid
        self.startTime = startTime
    }
}

/// One process of the current user, as read from the kernel. Deliberately not Codable: `args`
/// can carry tokens, so it is read only for the few processes a recognizer needs, and only labels
/// derived from it ever reach the menu, the CLI or the log.
public struct ProcessSample: Hashable, Sendable {
    public var pid: Int32
    public var ppid: Int32
    /// Seconds since 1970.
    public var startTime: Double
    /// Short kernel name (at most 16 characters).
    public var name: String
    /// Executable path; empty when the kernel would not say.
    public var path: String
    public var args: [String]
    /// Physical footprint in bytes: what Activity Monitor calls "Memory". Unlike resident size it
    /// includes memory that was compressed or swapped out. nil when the kernel refused to say.
    public var footprint: UInt64?
    /// User + system CPU time in nanoseconds.
    public var cpuNanos: UInt64
    public var cwd: String?
    /// TCP ports this process listens on.
    public var listeningPorts: [UInt16]
    /// The process macOS holds responsible (the app that launched an XPC service or VM).
    public var responsiblePid: Int32?
    /// Whether the process runs inside a macOS sandbox profile.
    public var sandboxed: Bool?

    public init(pid: Int32, ppid: Int32, startTime: Double, name: String, path: String = "", args: [String] = [],
                footprint: UInt64? = 0, cpuNanos: UInt64 = 0, cwd: String? = nil, listeningPorts: [UInt16] = [],
                responsiblePid: Int32? = nil, sandboxed: Bool? = nil) {
        self.pid = pid
        self.ppid = ppid
        self.startTime = startTime
        self.name = name
        self.path = path
        self.args = args
        self.footprint = footprint
        self.cpuNanos = cpuNanos
        self.cwd = cwd
        self.listeningPorts = listeningPorts
        self.responsiblePid = responsiblePid
        self.sandboxed = sandboxed
    }

    public var identity: ProcessIdentity { ProcessIdentity(pid: pid, startTime: startTime) }

    /// Last path component of the executable, falling back to the kernel name.
    public var executableName: String {
        path.isEmpty ? name : (path as NSString).lastPathComponent
    }
}

public enum MemoryPressure: String, Codable, Sendable {
    case normal, warn, critical, unknown

    /// `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warn, 4 critical.
    public init(kernelLevel: Int32?) {
        switch kernelLevel {
        case 1: self = .normal
        case 2: self = .warn
        case 4: self = .critical
        default: self = .unknown
        }
    }
}

/// Each reading is nil when the kernel refused it (a sandbox can deny `vm.swapusage`), so the
/// menu says "unavailable" instead of showing a measured-looking zero.
public struct MemoryStatus: Codable, Sendable, Equatable {
    public var physical: UInt64?
    /// App memory + wired + compressed, as Activity Monitor's "Memory Used".
    public var used: UInt64?
    public var compressed: UInt64?
    public var swapTotal: UInt64?
    public var swapUsed: UInt64?
    public var pressure: MemoryPressure

    public init(physical: UInt64?, used: UInt64?, compressed: UInt64?, swapTotal: UInt64?, swapUsed: UInt64?,
                pressure: MemoryPressure) {
        self.physical = physical
        self.used = used
        self.compressed = compressed
        self.swapTotal = swapTotal
        self.swapUsed = swapUsed
        self.pressure = pressure
    }

    // No swap percentage on purpose: macOS adds and removes swap files as needed, so "used of
    // allocated" rises and falls without memory demand changing. Alerts use `pressure`.
}

/// Everything read in one pass.
public struct SystemSample: Sendable {
    public var time: Date
    public var memory: MemoryStatus
    public var processes: [Int32: ProcessSample]
    /// How long the pass took, so a slow probe shows up in the log.
    public var collectSeconds: Double
    /// Docker Desktop's containers, read once a minute while Docker runs; nil when unknown.
    public var docker: DockerStatus?

    public init(time: Date, memory: MemoryStatus, processes: [Int32: ProcessSample], collectSeconds: Double = 0,
                docker: DockerStatus? = nil) {
        self.time = time
        self.memory = memory
        self.processes = processes
        self.collectSeconds = collectSeconds
        self.docker = docker
    }
}
