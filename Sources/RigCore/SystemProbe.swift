import Darwin
import Foundation

/// Reads processes and memory from the kernel. Read-only, no root, current user only.
public enum SystemProbe {
    /// Reads every process of this user. Command lines are read only where a recognizer needs
    /// them (`needsArguments`). Socket scans are the costliest part, so with `rescanDetails`
    /// false the ports, cwd and arguments of a process seen in `previous` are reused.
    /// `readDocker` false skips Docker's API (the stop re-checks need only the process table).
    /// `dockerSocket` (from config.json) is the only socket asked when set.
    public static func sample(now: Date = Date(), previous: SystemSample? = nil, rescanDetails: Bool = true,
                              readDocker: Bool = true, dockerSocket: String? = nil) -> SystemSample {
        let began = Date()
        let uid = getuid()
        var processes: [Int32: ProcessSample] = [:]
        for pid in allPids() where pid > 0 {
            guard let bsd = bsdInfo(pid), bsd.pbi_uid == uid else { continue }
            let name = cString(bsd.pbi_comm)
            let path = executablePath(pid) ?? ""
            let usage = resourceUsage(pid)
            var p = ProcessSample(
                pid: pid,
                ppid: Int32(bitPattern: bsd.pbi_ppid),
                startTime: Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1_000_000,
                name: name,
                path: path,
                footprint: usage?.footprint,
                cpuNanos: usage?.cpuNanos ?? 0,
                responsiblePid: Native.responsiblePid(pid),
                sandboxed: Native.isSandboxed(pid)
            )
            if !rescanDetails, let old = previous?.processes[pid], old.startTime == p.startTime, old.path == p.path {
                p.args = old.args
                p.cwd = old.cwd
                p.listeningPorts = old.listeningPorts
            } else {
                if needsArguments(p) { p.args = arguments(pid) }
                if Recognizers.outermostAppBundle(path) == nil || path.hasSuffix("/claude.app/Contents/MacOS/claude") {
                    p.cwd = currentDirectory(pid)
                    p.listeningPorts = listeningPorts(pid)
                }
            }
            // The pid may have exited and been reused while the details were read: keep the row
            // only if the same process is still there.
            guard let again = bsdInfo(pid), again.pbi_start_tvsec == bsd.pbi_start_tvsec,
                  again.pbi_start_tvusec == bsd.pbi_start_tvusec else { continue }
            processes[pid] = p
        }
        var docker: DockerStatus?
        if readDocker, processes.values.contains(where: { Recognizers.kind(of: $0) == .dockerDesktop }) {
            // Every sample while Docker answers (the list stays fresh); after a failure only once a
            // minute, so a Docker that accepts but never answers costs its timeout only then.
            docker = rescanDetails || previous?.docker != nil ? DockerProbe.read(now: now, previous: previous?.docker,
                                                                                         configuredSocket: dockerSocket) : nil
        }
        return SystemSample(time: now, memory: memory(), processes: processes,
                            collectSeconds: Date().timeIntervalSince(began), docker: docker)
    }

    /// Only these processes have their command line read: emulators (AVD name), simulators
    /// (device id), interpreters (script name of a server), and Claude (permission flag for the
    /// resume command). Everything else is classified by executable path alone.
    static func needsArguments(_ p: ProcessSample) -> Bool {
        let exe = p.executableName
        return exe.hasPrefix("qemu-system") || p.path.contains("/emulator/qemu/") || exe == "launchd_sim"
            || SessionRecords.looksLikeClaude(p) || Recognizers.interpreterNames.contains(exe) || exe.hasPrefix("python")
    }

    // MARK: processes

    static func allPids() -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 128)
        let count = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        return count > 0 ? Array(pids.prefix(Int(count))) : []
    }

    static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : nil
    }

    struct Usage { var footprint: UInt64; var cpuNanos: UInt64 }

    static func resourceUsage(_ pid: pid_t) -> Usage? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        // ri_user_time / ri_system_time are in Mach absolute time units.
        let ticks = info.ri_user_time &+ info.ri_system_time
        return Usage(footprint: info.ri_phys_footprint, cpuNanos: Native.machTicksToNanos(ticks))
    }

    /// argv from `KERN_PROCARGS2`. The environment that follows argv is never read.
    static func arguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
        return parseProcArgs(Array(buffer.prefix(size)))
    }

    /// Layout: argc (Int32), executable path, NUL padding, then argc NUL-terminated strings.
    static func parseProcArgs(_ bytes: [UInt8]) -> [String] {
        guard bytes.count > 4 else { return [] }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, argc < 4096 else { return [] }
        var index = 4
        while index < bytes.count, bytes[index] != 0 { index += 1 }     // executable path
        while index < bytes.count, bytes[index] == 0 { index += 1 }     // padding
        var args: [String] = []
        while args.count < Int(argc), index < bytes.count {
            let start = index
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            // An argument without its terminating NUL was cut off: the whole list is unreliable.
            guard index < bytes.count else { return [] }
            args.append(String(decoding: bytes[start..<index], as: UTF8.self))
            index += 1
        }
        return args.count == Int(argc) ? args : []
    }

    static func currentDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = cString(info.pvi_cdir.vip_path)
        return path.isEmpty ? nil : path
    }

    static func listeningPorts(_ pid: pid_t) -> [UInt16] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let filled = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        var ports = Set<UInt16>()
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size,
                  socket.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = socket.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            if port != 0 { ports.insert(port) }
        }
        return ports.sorted()
    }

    // MARK: memory

    /// Fetched once: every `mach_host_self()` call adds a send right that would otherwise leak.
    private static let hostPort = mach_host_self()

    public static func memory() -> MemoryStatus {
        let physical: UInt64? = sysctlValue("hw.memsize")
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        let haveSwap = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0
        let level: Int32? = sysctlValue("kern.memorystatus_vm_pressure_level")

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        } == KERN_SUCCESS
        let page = UInt64(vm_kernel_page_size)
        var used: UInt64?
        var compressed: UInt64?
        if ok {
            let internalPages = UInt64(stats.internal_page_count)
            let purgeable = UInt64(stats.purgeable_count)
            let app = internalPages > purgeable ? internalPages - purgeable : 0
            compressed = UInt64(stats.compressor_page_count) * page
            used = (app + UInt64(stats.wire_count)) * page + (compressed ?? 0)
        }
        return MemoryStatus(physical: physical, used: used, compressed: compressed,
                            swapTotal: haveSwap ? swap.xsu_total : nil, swapUsed: haveSwap ? swap.xsu_used : nil,
                            pressure: MemoryPressure(kernelLevel: level))
    }

    static func sysctlValue<T: FixedWidthInteger>(_ name: String) -> T? {
        var value = T.zero
        var size = MemoryLayout<T>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }

    static func cString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = bytes.firstIndex(of: 0) ?? bytes.count
            return String(decoding: bytes[..<end], as: UTF8.self)
        }
    }
}

/// Private but stable libSystem calls, looked up at run time so a missing symbol degrades to nil.
enum Native {
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private typealias SandboxCheckFn = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32

    private static let handle = dlopen(nil, RTLD_NOW)
    private static let responsible: ResponsibleFn? = dlsym(handle, "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: ResponsibleFn.self) }
    private static let sandboxCheck: SandboxCheckFn? = dlsym(handle, "sandbox_check")
        .map { unsafeBitCast($0, to: SandboxCheckFn.self) }
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func responsiblePid(_ pid: pid_t) -> Int32? {
        guard let responsible else { return nil }
        let value = responsible(pid)
        return value > 0 ? value : nil
    }

    static func isSandboxed(_ pid: pid_t) -> Bool? {
        guard let sandboxCheck else { return nil }
        return sandboxCheck(pid, nil, 0) == 1
    }

    static func machTicksToNanos(_ ticks: UInt64) -> UInt64 {
        guard timebase.denom != 0 else { return ticks }
        let (product, overflow) = ticks.multipliedReportingOverflow(by: UInt64(timebase.numer))
        return overflow ? ticks / UInt64(timebase.denom) * UInt64(timebase.numer) : product / UInt64(timebase.denom)
    }
}
