import Darwin
import Foundation

/// One running container, as Docker's own API reports it. Labels only: never environment
/// variables, commands or mounts (they can hold secrets).
public struct ContainerInfo: Codable, Sendable, Equatable, Hashable {
    /// Full 64-hex id (validated), for matching across samples.
    public var id: String
    public var name: String
    /// Docker Compose project and service, when the container was started by Compose.
    public var project: String?
    public var service: String?
    /// Memory as `docker stats` shows it: usage minus the file cache Linux can drop.
    public var memory: UInt64?
    /// Total CPU time used, in nanoseconds (for the change between two reads).
    public var cpuNanos: UInt64?
    /// Average CPU since the previous read, in % of one core.
    public var cpuPercent: Double?

    /// "postgres" for a Compose service, else the container name.
    public var label: String { service ?? name }
}

/// What Docker Desktop's Linux machine holds and what runs inside it.
public struct DockerStatus: Codable, Sendable, Equatable {
    public var time: Date
    /// Memory given to Docker's Linux machine (Settings → Resources → Memory).
    public var machineMemory: UInt64?
    public var containers: [ContainerInfo]

    public init(time: Date, machineMemory: UInt64?, containers: [ContainerInfo]) {
        self.time = time
        self.machineMemory = machineMemory
        self.containers = containers
    }

    public var containerMemory: UInt64 { containers.reduce(0) { $0 &+ ($1.memory ?? 0) } }
    /// Some container could not be measured (stats failed, timed out, or past the first 30).
    public var someUnmeasured: Bool { containers.contains { $0.memory == nil } }
}

/// Reads Docker Desktop's API over its local socket: GET requests with fixed paths only, never
/// anything that changes a container. Inside an agent sandbox the socket is closed: no data.
public enum DockerProbe {
    /// Docker Desktop's own socket in current versions.
    public static func socketPath(home: String = NSHomeDirectory()) -> String {
        home + "/.docker/run/docker.sock"
    }

    /// Sockets that may lead to Docker Desktop, each once (a symlink to one already listed is
    /// dropped): the one from config.json alone if set; else Docker Desktop's own, the Unix socket
    /// in `DOCKER_HOST`, and `/var/run/docker.sock` (older Docker Desktop). Other engines (Colima,
    /// OrbStack) answer on some of these too; `read` accepts only an engine that says it is Docker
    /// Desktop, so their containers are never shown as Docker Desktop's.
    public static func candidateSockets(home: String = NSHomeDirectory(), configured: String? = nil,
                                        environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        if let configured { return [configured] }
        var paths = [socketPath(home: home)]
        if let host = environment["DOCKER_HOST"], host.hasPrefix("unix://"),
           let path = RigConfig.absolutePath(host, home: home) { paths.append(path) }
        paths.append("/var/run/docker.sock")
        var seen = Set<String>()
        return paths.filter { seen.insert(($0 as NSString).resolvingSymlinksInPath).inserted }
    }

    /// nil when Docker Desktop does not answer, or something else answers. Stops asking for
    /// container details after `budget` seconds; those containers stay unmeasured.
    public static func read(now: Date = Date(), previous: DockerStatus?, home: String = NSHomeDirectory(),
                            configuredSocket: String? = nil,
                            timeout: TimeInterval = 2, budget: TimeInterval = 3) -> DockerStatus? {
        let began = Date()
        var found: (socket: String, info: EngineInfo)?
        for socket in candidateSockets(home: home, configured: configuredSocket) where FileManager.default.fileExists(atPath: socket) {
            if let data = get("/info", socket: socket, timeout: timeout), let info = parseInfo(data), info.isDockerDesktop {
                found = (socket, info)
                break
            }
        }
        guard let (socket, info) = found,
              let list = get("/containers/json", socket: socket, timeout: timeout),
              var containers = parseContainers(list) else { return nil }
        for i in containers.indices.prefix(30) {
            guard Date().timeIntervalSince(began) < budget,
                  let data = get("/containers/\(containers[i].id)/stats?stream=false&one-shot=true", socket: socket,
                                 timeout: timeout) else { continue }
            let stats = parseStats(data)
            containers[i].memory = stats.memory
            containers[i].cpuNanos = stats.cpuNanos
        }
        if let previous, now > previous.time {
            let old = Dictionary(previous.containers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for i in containers.indices {
                guard let new = containers[i].cpuNanos, let before = old[containers[i].id]?.cpuNanos, new >= before else { continue }
                containers[i].cpuPercent = Double(new - before) / (now.timeIntervalSince(previous.time) * 1e9) * 100
            }
        }
        return DockerStatus(time: now, machineMemory: info.memory, containers: containers)
    }

    // MARK: parsing (pure, tested)

    static func parseContainers(_ data: Data) -> [ContainerInfo]? {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        // One entry that does not parse makes the whole answer unknown, never a shorter list.
        guard list.allSatisfy({ ($0["Id"] as? String).map(isContainerId) == true }) else { return nil }
        return list.compactMap { c in
            guard let id = c["Id"] as? String else { return nil }
            let rawName = ((c["Names"] as? [String])?.first ?? String(id.prefix(12)))
            let name = Recognizers.sanitizedLabel(rawName.hasPrefix("/") ? String(rawName.dropFirst()) : rawName)
            let labels = c["Labels"] as? [String: String] ?? [:]
            let project = labels["com.docker.compose.project"].map(Recognizers.sanitizedLabel).flatMap { $0.isEmpty ? nil : $0 }
            let service = labels["com.docker.compose.service"].map(Recognizers.sanitizedLabel).flatMap { $0.isEmpty ? nil : $0 }
            return ContainerInfo(id: id, name: name.isEmpty ? String(id.prefix(12)) : name, project: project, service: service)
        }
    }

    /// `docker stats` memory: usage minus inactive file cache (cgroup v2 `inactive_file`, v1 `total_inactive_file`).
    static func parseStats(_ data: Data) -> (memory: UInt64?, cpuNanos: UInt64?) {
        guard let s = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil) }
        var memory: UInt64?
        if let m = s["memory_stats"] as? [String: Any], let usage = number(m["usage"]) {
            let stats = m["stats"] as? [String: Any] ?? [:]
            let cache = number(stats["inactive_file"]) ?? number(stats["total_inactive_file"]) ?? 0
            memory = usage > cache ? usage - cache : usage
        }
        let cpu = ((s["cpu_stats"] as? [String: Any])?["cpu_usage"] as? [String: Any]).flatMap { number($0["total_usage"]) }
        return (memory, cpu)
    }

    struct EngineInfo: Equatable {
        var memory: UInt64?
        /// `OperatingSystem` is "Docker Desktop" for Docker Desktop's engine.
        var isDockerDesktop: Bool
    }

    static func parseInfo(_ data: Data) -> EngineInfo? {
        guard let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return EngineInfo(memory: number(info["MemTotal"]), isDockerDesktop: (info["OperatingSystem"] as? String) == "Docker Desktop")
    }

    static func isContainerId(_ s: String) -> Bool {
        s.count == 64 && s.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    private static func number(_ value: Any?) -> UInt64? {
        guard let n = value as? NSNumber, n.doubleValue >= 0 else { return nil }
        return n.uint64Value
    }

    /// Splits an HTTP/1.x response; decodes a chunked body. nil unless the status is 200.
    static func parseHTTP(_ data: Data) -> Data? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<split.lowerBound], as: UTF8.self).lowercased()
        guard let status = head.split(separator: "\r\n").first, status.hasPrefix("http/1."),
              status.split(separator: " ").dropFirst().first == "200" else { return nil }
        let body = Data(data[split.upperBound...])
        guard head.contains("transfer-encoding: chunked") else { return body }
        var out = Data()
        var rest = body[...]
        let crlf = Data("\r\n".utf8)
        while let lineEnd = rest.range(of: crlf) {
            let sizeText = String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";", omittingEmptySubsequences: false).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard !sizeText.isEmpty, sizeText.allSatisfy(\.isHexDigit), let size = Int(sizeText, radix: 16) else { return nil }
            let start = lineEnd.upperBound
            if size == 0 { return out }
            let remaining = rest.distance(from: start, to: rest.endIndex)
            guard remaining >= 2, size <= remaining - 2 else { return nil }   // never add to an untrusted size
            let end = rest.index(start, offsetBy: size)
            guard rest[end...].starts(with: crlf) else { return nil }
            out.append(contentsOf: rest[start..<end])
            rest = rest[rest.index(end, offsetBy: 2)...]
        }
        return nil
    }

    // MARK: socket

    /// One GET over the Unix socket, HTTP/1.0 so the server closes the connection when done.
    static func get(_ path: String, socket: String, timeout: TimeInterval, limit: Int = 8 << 20) -> Data? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        let bytes = Array(socket.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return nil }
        let request = Array("GET \(path) HTTP/1.0\r\nHost: docker\r\n\r\n".utf8)
        var sent = 0
        while sent < request.count {
            let n = request.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, $0.count - sent) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            sent += n
        }
        var response = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while Date() < deadline {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n == 0 { return parseHTTP(response) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            response.append(contentsOf: buffer[0..<n])
            guard response.count <= limit else { return nil }
        }
        return nil
    }
}
