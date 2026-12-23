import Foundation
import SystemConfiguration

// Gigaferry NAS: the HTTP API of the Docker server (gigaferry-nas/docs/DESIGN.md "HTTP API"), the JSON shapes the
// Mac uses, and the pairing file. Decoding is lenient on purpose: a field the server leaves out (or a newer server
// adds) never makes a whole job list unreadable.

// MARK: - Lenient decoding helpers

struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

extension KeyedDecodingContainer where Key == AnyKey {
    func str(_ k: String, _ def: String = "") -> String { ((try? decodeIfPresent(String.self, forKey: AnyKey(k))) ?? nil) ?? def }
    func optStr(_ k: String) -> String? {
        guard let s = (try? decodeIfPresent(String.self, forKey: AnyKey(k))) ?? nil, !s.isEmpty else { return nil }
        return s
    }
    func bool(_ k: String, _ def: Bool = false) -> Bool { ((try? decodeIfPresent(Bool.self, forKey: AnyKey(k))) ?? nil) ?? def }
    /// A number written as an integer or a float (Go writes both); nil when absent or null
    func optNum(_ k: String) -> Double? {
        if let i = (try? decodeIfPresent(Int64.self, forKey: AnyKey(k))) ?? nil { return Double(i) }
        return (try? decodeIfPresent(Double.self, forKey: AnyKey(k))) ?? nil
    }
    func num(_ k: String) -> Double { optNum(k) ?? 0 }
    func int64(_ k: String) -> Int64 {
        if let i = (try? decodeIfPresent(Int64.self, forKey: AnyKey(k))) ?? nil { return i }
        return Int64(((try? decodeIfPresent(Double.self, forKey: AnyKey(k))) ?? nil) ?? 0)
    }
    func int(_ k: String) -> Int { Int(clamping: int64(k)) }
    func obj<T: Decodable>(_ k: String, _ t: T.Type) -> T? { (try? decodeIfPresent(T.self, forKey: AnyKey(k))) ?? nil }
}

// MARK: - API shapes

/// Where a NAS job reads or writes: a cloud remote on the NAS (`remote` + path inside it) or a folder on the NAS
/// (`path` absolute, inside one of the NAS roots).
struct NASEndpoint: Codable, Equatable {
    var type: String                 // "remote" | "local"
    var remote: String? = nil
    var path: String
    /// Shared drive id / "Shared with me" (only sent for those locations; see NASLink.endpoint(spec:path:))
    var drive: String? = nil
    var sharedWithMe: Bool? = nil

    static func remote(_ name: String, path: String) -> NASEndpoint { NASEndpoint(type: "remote", remote: name, path: path) }
    static func local(_ path: String) -> NASEndpoint { NASEndpoint(type: "local", path: path) }

    init(type: String, remote: String? = nil, path: String, drive: String? = nil, sharedWithMe: Bool? = nil) {
        self.type = type; self.remote = remote; self.path = path; self.drive = drive; self.sharedWithMe = sharedWithMe
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        type = c.str("type"); remote = c.optStr("remote"); path = c.str("path")
        drive = c.optStr("drive")
        sharedWithMe = c.bool("sharedWithMe") ? true : nil
    }
    /// The JSON body form (nil fields left out)
    var json: [String: Any] {
        var d: [String: Any] = ["type": type, "path": path]
        if let remote { d["remote"] = remote }
        if let drive { d["drive"] = drive }
        if sharedWithMe == true { d["sharedWithMe"] = true }
        return d
    }
}

struct NASTransferringFile: Decodable, Equatable {
    var name: String, bytes: Int64, size: Int64, speed: Double
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        name = c.str("name"); bytes = c.int64("bytes"); size = c.int64("size"); speed = c.num("speed")
    }
}

struct NASProgress: Decodable, Equatable {
    var bytes: Int64 = 0, totalBytes: Int64 = 0
    var files = 0, totalFiles = 0
    var speed: Double = 0
    var eta: Double? = nil
    var errors = 0, checks = 0
    var listing = false
    var transferring: [NASTransferringFile] = []

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        bytes = c.int64("bytes"); totalBytes = c.int64("totalBytes")
        files = c.int("files"); totalFiles = c.int("totalFiles")
        speed = c.num("speed"); eta = c.optNum("eta")
        errors = c.int("errors"); checks = c.int("checks")
        listing = c.bool("listing")
        transferring = c.obj("transferring", [NASTransferringFile].self) ?? []
    }
    var fraction: Double { totalBytes > 0 ? min(1, max(0, Double(bytes) / Double(totalBytes))) : 0 }
}

struct NASJobError: Decodable, Equatable {
    var code: String, message: String, hint: String?
    /// rclone's own words (server extension), for a tooltip
    var detail: String?
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        code = c.str("code", "unknown"); message = c.str("message"); hint = c.optStr("hint"); detail = c.optStr("detail")
    }
}

struct NASVerify: Decodable, Equatable {
    var state: String, missing: Int, differ: Int
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        state = c.str("state"); missing = c.int("missing"); differ = c.int("differ")
    }
}

/// A job in the NAS queue (DESIGN.md `Job`)
struct NASJob: Decodable, Equatable, Identifiable {
    enum State: String {
        case queued, running, verifying, paused, waiting, done, failed, canceled, unknown
        var isFinished: Bool { self == .done || self == .failed || self == .canceled }
        var isActive: Bool { !isFinished && self != .unknown }
    }
    var id: String
    var kind: String                // download | upload | copy
    var title: String
    var stateRaw: String
    var src: NASEndpoint?
    var dst: NASEndpoint?
    var files: [String]?            // options.files
    var createdAt: String?
    var startedAt: String?
    var finishedAt: String?
    var progress: NASProgress
    var attempts: Int
    var retryAt: String?
    var error: NASJobError?
    var verify: NASVerify?
    var origin: String?
    var deviceName: String?

    var state: State { State(rawValue: stateRaw) ?? .unknown }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        id = c.str("id")
        kind = c.str("kind", "download")
        title = c.str("title")
        stateRaw = c.str("state", "queued")
        src = c.obj("src", NASEndpoint.self)
        dst = c.obj("dst", NASEndpoint.self)
        if let o = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("options")) {
            files = o.obj("files", [String].self)
        }
        createdAt = c.optStr("createdAt"); startedAt = c.optStr("startedAt"); finishedAt = c.optStr("finishedAt")
        progress = c.obj("progress", NASProgress.self) ?? NASProgress()
        attempts = c.int("attempts")
        retryAt = c.optStr("retryAt")
        error = c.obj("error", NASJobError.self)
        verify = c.obj("verify", NASVerify.self)
        origin = c.optStr("origin")
        deviceName = c.optStr("deviceName")
    }

    var started: Date? { NASDate.parse(startedAt) }
    var finished: Date? { NASDate.parse(finishedAt) }
    var retryDate: Date? { NASDate.parse(retryAt) }
    /// Seconds between start and finish (finished jobs)
    var duration: Double? {
        guard let s = started, let f = finished, f > s else { return nil }
        return f.timeIntervalSince(s)
    }
}

/// Folder listing on the NAS or in a cloud (DESIGN.md `Entry`)
struct NASEntry: Decodable, Equatable {
    var name: String, isDir: Bool, size: Int64, modTime: String?, id: String?
    /// Absolute path of a NAS folder entry (server extension; nil from older servers → join it yourself)
    var path: String?
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        name = c.str("name"); isDir = c.bool("isDir"); size = c.int64("size"); modTime = c.optStr("modTime"); id = c.optStr("id")
        path = c.optStr("path")
    }
}

struct NASListing: Decodable {
    var path: String, entries: [NASEntry]
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        path = c.str("path"); entries = c.obj("entries", [NASEntry].self) ?? []
    }
}

struct NASHealth: Decodable {
    var ok: Bool, version: String, rclone: String, setupNeeded: Bool, authenticated: Bool
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        ok = c.bool("ok", true); version = c.str("version"); rclone = c.str("rclone")
        setupNeeded = c.bool("setupNeeded"); authenticated = c.bool("authenticated")
    }
}

struct NASStatus: Decodable, Equatable {
    var version: String, rclone: String, hostname: String, roots: [String]
    var speed: Double, todayUploaded: Int64
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        version = c.str("version"); rclone = c.str("rclone"); hostname = c.str("hostname")
        roots = c.obj("roots", [String].self) ?? []
        speed = c.num("speed"); todayUploaded = c.int64("todayUploaded")
    }
    init(version: String, rclone: String, hostname: String, roots: [String]) {
        self.version = version; self.rclone = rclone; self.hostname = hostname; self.roots = roots; speed = 0; todayUploaded = 0
    }
}

/// A cloud account the NAS is signed in to (DESIGN.md `Remote`)
struct NASRemote: Decodable, Equatable {
    var name: String, type: String, account: String?, ownClient: Bool
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        name = c.str("name"); type = c.str("type"); account = c.optStr("account"); ownClient = c.bool("ownClient")
    }
    init(name: String, type: String, account: String?) { self.name = name; self.type = type; self.account = account; ownClient = false }
}

struct NASClaim: Decodable {
    var token: String, version: String?, hostname: String?, deviceID: String?
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        token = c.str("token")
        if let s = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("server")) {
            version = s.optStr("version"); hostname = s.optStr("hostname")
        }
        deviceID = c.optStr("deviceId") ?? c.optStr("id")
        if deviceID == nil, let d = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("device")) { deviceID = d.optStr("id") }
    }
}

enum NASDate {
    nonisolated(unsafe) private static let frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    nonisolated(unsafe) private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()
    private static let lock = NSLock()
    /// RFC 3339 as Go writes it (with or without fractional seconds; Go's nanoseconds are trimmed to milliseconds)
    static func parse(_ s: String?) -> Date? {
        guard var s, !s.isEmpty, !s.hasPrefix("0001-") else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let d = plain.date(from: s) ?? frac.date(from: s) { return d }
        if let dot = s.firstIndex(of: "."), let tz = s[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            let digits = s[s.index(after: dot)..<tz].prefix(3)
            s = String(s[..<dot]) + "." + digits + String(s[tz...])
            return frac.date(from: s)
        }
        return nil
    }
}

// MARK: - Errors

enum NASError: LocalizedError, Equatable {
    case notPaired
    case badAddress
    case badCode
    case unreachable(String)
    /// macOS is holding the request back: the "use the local network?" question is open, or the answer was no
    case localNetworkBlocked
    case unauthorized
    case server(code: String, message: String, status: Int)
    case badResponse(Int)

    var errorDescription: String? {
        switch self {
        case .notPaired: return L("这台 Mac 还没有和 NAS 配对。", "This Mac isn't paired with a NAS yet.")
        case .badAddress: return L("NAS 地址看起来不对，例如：http://192.168.1.20:8686", "That NAS address doesn't look right. Example: http://192.168.1.20:8686")
        case .badCode: return L("配对码是 8 个字母或数字（在 NAS 网页 → 设置 → 配对 Mac 里看到）。", "The pairing code is 8 letters or digits (shown on the NAS page → Settings → Pair a Mac).")
        case .unreachable(let m): return L("连不上 NAS：", "Can't reach the NAS: ") + m
        case .localNetworkBlocked:
            return L("macOS 可能没有允许 Gigaferry 访问本地网络。打开「系统设置 → 隐私与安全性 → 本地网络」，打开 Gigaferry，然后再试。",
                     "macOS may not allow Gigaferry to use the local network. Open System Settings → Privacy & Security → Local Network, turn on Gigaferry, then try again.")
        case .unauthorized: return L("NAS 不再认这台 Mac（可能在 NAS 的设置里被移除了）。请重新配对。", "The NAS no longer accepts this Mac (it may have been removed in the NAS settings). Pair again.")
        case .server(_, let message, let status):
            return message.isEmpty ? L("NAS 返回错误（HTTP \(status)）", "The NAS returned an error (HTTP \(status))") : message
        case .badResponse(let status): return L("NAS 的回应看不懂（HTTP \(status)）。NAS 上的 Gigaferry 可能需要更新。", "Couldn't read the NAS's answer (HTTP \(status)). Gigaferry on the NAS may need an update.")
        }
    }
    var code: String? { if case .server(let c, _, _) = self { return c }; return nil }
    /// The reason without "Can't reach the NAS:" in front (rows that already say so)
    var shortReason: String { if case .unreachable(let m) = self { return m }; return localizedDescription }
}

// MARK: - Address

enum NASAddress {
    static let defaultPort = 8686

    /// "192.168.1.20", "nas.local:8686", "http://192.168.1.20:8686/" → "http://192.168.1.20:8686" (a path prefix,
    /// e.g. behind a reverse proxy, is kept). Plain http without a port means the NAS server's port 8686.
    static func normalize(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(" ") else { return nil }
        if !s.contains("://") { s = "http://" + s }
        guard var c = URLComponents(string: s), let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty else { return nil }
        c.scheme = scheme
        if c.port == nil && scheme == "http" { c.port = defaultPort }
        c.query = nil; c.fragment = nil; c.user = nil; c.password = nil
        var p = c.path
        while p.hasSuffix("/") { p.removeLast() }
        if p.hasSuffix("/api") { p.removeLast(4) }        // someone pasted an API URL
        c.path = p
        return c.url
    }

    /// True for addresses on the local network (private IPv4 ranges, link-local, loopback, ".local", single-label names)
    static func isLocal(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa") || !host.contains(".") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return host.hasPrefix("fe80:") || host.hasPrefix("fd") || host == "::1" }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        case (100, 64...127): return true     // CGNAT / Tailscale
        default: return false
        }
    }

    /// Pairing codes: 8 characters A–Z / 2–9. Spaces, dashes and lower case are tolerated.
    static func normalizeCode(_ raw: String) -> String? {
        let s = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        guard s.count == 8, s.allSatisfy({ ("A"..."Z").contains($0) || ("2"..."9").contains($0) }) else { return nil }
        return s
    }

    /// The Mac's name as shown in System Settings → General → Sharing (what the NAS lists under Paired Macs)
    static func deviceName() -> String {
        if let n = SCDynamicStoreCopyComputerName(nil, nil) as String?, !n.isEmpty { return n }
        if let n = Host.current().localizedName, !n.isEmpty { return n }
        return ProcessInfo.processInfo.hostName
    }
}

// MARK: - Pairing file

/// Address + device token, in `<data folder>/nas-pairing.json` with 0600 permissions (like rclone.conf; the
/// token is a password for the NAS). Never logged, never shown.
struct NASPairing: Codable, Equatable {
    var address: String
    var token: String
    var deviceName: String
    var hostname: String?
    var version: String?
    var deviceID: String?
    var pairedAt: Date
    /// Other addresses of the same NAS (NASRoutes); `address` is the one in use. Missing in files from before 1.8.
    var others: [String]?

    var url: URL? { URL(string: address) }
    var allAddresses: [String] { [address] + (others ?? []).filter { $0 != address } }

    static var fileURL: URL { AppPaths.supportDir.appendingPathComponent("nas-pairing.json") }

    static func load() -> NASPairing? {
        let u = fileURL
        guard let d = try? Data(contentsOf: u) else { return nil }
        // Tighten permissions a copy or a restore may have loosened
        if let p = (try? FileManager.default.attributesOfItem(atPath: u.path))?[.posixPermissions] as? NSNumber, p.intValue & 0o077 != 0 {
            chmod(u.path, 0o600)
        }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let p = try? dec.decode(NASPairing.self, from: d), !p.token.isEmpty, URL(string: p.address) != nil else { return nil }
        return p
    }

    /// Atomic write: a 0600 temp file renamed over the old one (no moment with a world-readable token)
    func save() throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        let dir = AppPaths.supportDir
        let tmp = dir.appendingPathComponent(".nas-pairing.\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let h = try FileHandle(forWritingTo: tmp)
            try h.write(contentsOf: data)
            try h.close()
            chmod(tmp.path, 0o600)
            guard rename(tmp.path, Self.fileURL.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    static func delete() { try? FileManager.default.removeItem(at: fileURL) }
}

// MARK: - HTTP client

/// One NAS, one token. Thread-safe (immutable); every call is a fresh ephemeral request (no cookies, no cache).
final class NASClient: @unchecked Sendable {
    let base: URL
    let token: String?
    let session: URLSession

    init(base: URL, token: String?, timeout: TimeInterval = 12) {
        self.base = base
        self.token = token
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout * 3, 30)
        cfg.waitsForConnectivity = false
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        session = URLSession(configuration: cfg)
    }
    deinit { session.finishTasksAndInvalidate() }

    /// Strict percent-encoding (Go reads "+" in a query as a space)
    static func encode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"))
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    func url(_ path: String, query: [(String, String)] = []) -> URL? {
        var s = base.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        s += "/api/" + path
        if !query.isEmpty { s += "?" + query.map { Self.encode($0.0) + "=" + Self.encode($0.1) }.joined(separator: "&") }
        return URL(string: s)
    }

    /// Raw request → (status, body). Network failures become .unreachable with the system's own sentence.
    func raw(_ method: String, _ path: String, query: [(String, String)] = [], body: [String: Any]? = nil,
             extraHeaders: [String: String] = [:]) async throws -> (Int, Data) {
        guard let u = url(path, query: query) else { throw NASError.badAddress }
        var req = URLRequest(url: u)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("1", forHTTPHeaderField: "X-Gigaferry")
        req.setValue("Gigaferry-Mac/\(AppInfo.version)", forHTTPHeaderField: "User-Agent")
        if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, resp) = try await session.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch let e as URLError {
            if Self.localNetworkBlocked(e, localHost: NASAddress.isLocal(u)) { throw NASError.localNetworkBlocked }
            throw NASError.unreachable(Self.describe(e, localHost: NASAddress.isLocal(u)))
        }
    }

    /// macOS asks once whether an app may use the local network; until the answer is yes, requests to the NAS fail as
    /// "offline" (the path says "Local network prohibited")
    static func localNetworkBlocked(_ e: URLError, localHost: Bool) -> Bool {
        let path = String(describing: (e as NSError).userInfo["_NSURLErrorNWPathKey"] ?? "")
        return path.localizedCaseInsensitiveContains("local network prohibited") || (localHost && e.code == .notConnectedToInternet)
    }

    static func describe(_ e: URLError, localHost: Bool = false) -> String {
        if localNetworkBlocked(e, localHost: localHost) { return NASError.localNetworkBlocked.localizedDescription }
        switch e.code {
        case .timedOut: return L("等待超时。NAS 开着吗？", "timed out. Is the NAS on?")
        case .cannotConnectToHost: return L("NAS 拒绝连接。Gigaferry NAS 在运行吗？端口对吗（默认 8686）？", "the NAS refused the connection. Is Gigaferry NAS running, and is the port right (8686 by default)?")
        case .cannotFindHost, .dnsLookupFailed: return L("找不到这个地址。", "this address can't be found.")
        case .notConnectedToInternet, .networkConnectionLost: return L("这台 Mac 没有联网。", "this Mac is offline.")
        case .appTransportSecurityRequiresSecureConnection:
            return L("macOS 只允许用 https 连接这个名字。请改用 NAS 的 IP 地址，例如 http://192.168.1.20:8686。",
                     "macOS only allows https for this name. Use the NAS's IP address instead, e.g. http://192.168.1.20:8686.")
        default: return e.localizedDescription
        }
    }

    /// JSON request decoded as T; 4xx/5xx become NASError (401 → .unauthorized)
    func call<T: Decodable>(_ method: String, _ path: String, query: [(String, String)] = [], body: [String: Any]? = nil,
                            extraHeaders: [String: String] = [:], as type: T.Type) async throws -> T {
        let (status, data) = try await raw(method, path, query: query, body: body, extraHeaders: extraHeaders)
        try Self.check(status, data)
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw NASError.badResponse(status) }
    }

    /// JSON request whose answer doesn't matter beyond success
    func send(_ method: String, _ path: String, body: [String: Any]? = nil) async throws {
        let (status, data) = try await raw(method, path, body: body)
        try Self.check(status, data)
    }

    static func check(_ status: Int, _ data: Data) throws {
        guard status >= 200 && status < 300 else {
            if status == 401 { throw NASError.unauthorized }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let err = obj?["error"] as? [String: Any]
            let code = err?["code"] as? String ?? "http_\(status)"
            let msg = err?["message"] as? String ?? (obj?["error"] as? String ?? "")
            throw NASError.server(code: code, message: msg, status: status)
        }
    }

    // MARK: Routes the Mac uses

    func health() async throws -> NASHealth { try await call("GET", "health", as: NASHealth.self) }
    func status() async throws -> NASStatus { try await call("GET", "status", as: NASStatus.self) }
    func claim(code: String, deviceName: String) async throws -> NASClaim {
        try await call("POST", "pair/claim", body: ["code": code, "deviceName": deviceName], as: NASClaim.self)
    }
    func remotes() async throws -> [NASRemote] { try await call("GET", "remotes", as: [NASRemote].self) }
    /// `account`: the Google email when the Mac knows it (server extension, docs/API-NOTES.md)
    func importRemote(name: String, config: [String: Any], account: String? = nil) async throws -> NASRemote {
        var body: [String: Any] = ["name": name, "config": config]
        if let account, !account.isEmpty { body["account"] = account }
        return try await call("POST", "remotes/import", body: body, as: NASRemote.self)
    }
    func browseLocal(_ path: String) async throws -> NASListing {
        try await call("GET", "browse/local", query: [("path", path)], as: NASListing.self)
    }
    func mkdir(_ path: String) async throws { try await send("POST", "local/mkdir", body: ["path": path]) }
    func jobs() async throws -> [NASJob] { try await call("GET", "jobs", as: [NASJob].self) }
    func createJob(kind: String, src: NASEndpoint, dst: NASEndpoint, options: [String: Any]) async throws -> NASJob {
        var body: [String: Any] = ["kind": kind, "src": src.json, "dst": dst.json]
        if !options.isEmpty { body["options"] = options }
        return try await call("POST", "jobs", body: body, as: NASJob.self)
    }
    func jobAction(_ id: String, _ action: String) async throws -> NASJob {
        try await call("POST", "jobs/\(Self.encode(id))/\(action)", as: NASJob.self)
    }
    func deleteJob(_ id: String) async throws { try await send("DELETE", "jobs/\(Self.encode(id))") }
    func clearJobs() async throws { try await send("POST", "jobs/clear") }

    // MARK: File manager (gigaferry-nas docs/FILES.md, API-NOTES "File manager")

    struct UploadSession { var id: String; var chunkSize: Int; var chunks: Int; var target: String }
    /// `POST /api/uploads` — a chunked, resumable upload into a NAS folder (`name` may contain sub-folders)
    func createUpload(dir: String, name: String, size: Int64, mtime: Date?, conflict: String = "keepBoth", then: [String: Any]? = nil) async throws -> UploadSession {
        var body: [String: Any] = ["dir": dir, "name": name, "size": size, "conflict": conflict]
        if let mtime { body["mtime"] = Int64(mtime.timeIntervalSince1970 * 1000) }
        if let then { body["then"] = then }
        let (status, data) = try await raw("POST", "uploads", body: body)
        try Self.check(status, data)
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let id = o["id"] as? String else { throw NASError.badResponse(status) }
        return UploadSession(id: id, chunkSize: (o["chunkSize"] as? NSNumber)?.intValue ?? (8 << 20),
                             chunks: (o["chunks"] as? NSNumber)?.intValue ?? 0, target: o["target"] as? String ?? "")
    }
    /// `PUT /api/uploads/{id}/chunks/{n}` with the chunk's CRC-32C
    func putChunk(_ id: String, _ n: Int, _ data: Data) async throws {
        guard let u = url("uploads/\(Self.encode(id))/chunks/\(n)") else { throw NASError.badAddress }
        var r = URLRequest(url: u)
        r.httpMethod = "PUT"
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        r.setValue(String(format: "%08x", CRC32C.checksum(data)), forHTTPHeaderField: "X-Chunk-CRC32C")
        r.setValue("1", forHTTPHeaderField: "X-Gigaferry")
        if let token { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        r.timeoutInterval = 120
        do {
            let (d, resp) = try await session.upload(for: r, from: data)
            try Self.check((resp as? HTTPURLResponse)?.statusCode ?? 0, d)
        } catch let e as URLError { throw NASError.unreachable(Self.describe(e, localHost: NASAddress.isLocal(u))) }
    }
    /// Missing chunk numbers of an upload (`GET /api/uploads/{id}` bitmap), nil when the NAS no longer knows it
    func uploadMissing(_ id: String) async throws -> (missing: [Int], chunks: Int, chunkSize: Int)? {
        let (status, data) = try await raw("GET", "uploads/\(Self.encode(id))")
        if status == 404 { return nil }
        try Self.check(status, data)
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw NASError.badResponse(status) }
        let chunks = (o["chunks"] as? NSNumber)?.intValue ?? 0
        let cs = (o["chunkSize"] as? NSNumber)?.intValue ?? (8 << 20)
        if let b64 = o["bitmap"] as? String, let bits = Data(base64Encoded: b64) {
            let missing = (0..<chunks).filter { i in i / 8 >= bits.count || bits[i / 8] & UInt8(1 << (i % 8)) == 0 }
            return (missing, chunks, cs)
        }
        return ((o["missing"] as? [NSNumber])?.map(\.intValue) ?? [], chunks, cs)
    }
    func completeUpload(_ id: String) async throws -> String {
        let (status, data) = try await raw("POST", "uploads/\(Self.encode(id))/complete")
        try Self.check(status, data)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["path"] as? String ?? ""
    }
    func abortUpload(_ id: String) async { _ = try? await raw("DELETE", "uploads/\(Self.encode(id))") }

    /// `GET /api/files?path=` with an optional Range (resumable downloads)
    func fileRequest(_ path: String, from offset: Int64 = 0, inline: Bool = false) -> URLRequest? {
        var q = [("path", path)]
        if inline { q.append(("inline", "1")) }
        guard let u = url("files", query: q) else { return nil }
        var r = URLRequest(url: u)
        r.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if offset > 0 { r.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        if let token { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        r.timeoutInterval = 60
        return r
    }
    func fileData(_ path: String, inline: Bool = true) async throws -> Data {
        guard let r = fileRequest(path, inline: inline) else { throw NASError.badAddress }
        do {
            let (d, resp) = try await session.data(for: r)
            try Self.check((resp as? HTTPURLResponse)?.statusCode ?? 0, d)
            return d
        } catch let e as URLError { throw NASError.unreachable(Self.describe(e)) }
    }

    func localRename(_ path: String, to name: String) async throws -> String {
        let (status, data) = try await raw("POST", "local/rename", body: ["path": path, "name": name])
        try Self.check(status, data)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["path"] as? String ?? ""
    }
    func localDelete(_ paths: [String]) async throws -> [String] {
        let (status, data) = try await raw("POST", "local/delete", body: ["paths": paths])
        try Self.check(status, data)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["trashed"] as? [String] ?? []
    }
    func localMove(_ paths: [String], to dest: String, conflict: String = "keepBoth") async throws -> [String] {
        let (status, data) = try await raw("POST", "local/move", body: ["paths": paths, "dest": dest, "conflict": conflict])
        try Self.check(status, data)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["paths"] as? [String] ?? []
    }

    // MARK: Speed monitor (gigaferry-nas docs/DASHBOARD.md)

    /// This Mac's link speeds (device token only), every 2 s while active and once when it goes idle
    func postDeviceStats(_ links: [FlowLink], nic: [NICRate] = []) async throws {
        var body: [String: Any] = ["links": links.map(\.reportJSON)]
        if !nic.isEmpty { body["nic"] = nic.map(\.json) }   // this Mac's interfaces (Ethernet / Wi-Fi), for the dashboard
        try await send("POST", "devices/stats", body: body)
    }
    func statsLive() async throws -> NASStatsLive { try await call("GET", "stats/live", as: NASStatsLive.self) }
    func speedtestResults() async throws -> [String: NASSpeedResult] {
        let (status, data) = try await raw("GET", "speedtest/results")
        try Self.check(status, data)
        return NASSpeedResult.decodeMap(data)
    }
    /// Start a speed test the NAS runs itself: "google" (NAS ↔ a cloud account) or "disk" (a NAS folder)
    func startSpeedtest(kind: String, remote: String? = nil, root: String? = nil, sizeMB: Int) async throws -> NASSpeedProgress {
        var body: [String: Any] = ["kind": kind, "sizeMB": sizeMB]
        if let remote { body["remote"] = remote }
        if let root { body["root"] = root }
        return try await call("POST", "speedtest", body: body, as: NASSpeedProgress.self)
    }
    /// The running test, nil when none is
    func speedtestCurrent() async throws -> NASSpeedProgress? {
        let (status, data) = try await raw("GET", "speedtest/current")
        try Self.check(status, data)
        return try? JSONDecoder().decode(NASSpeedProgress.self, from: data)
    }
    func logTail(_ n: Int) async throws -> [String] {
        let (status, data) = try await raw("GET", "logs", query: [("tail", String(n))])
        try Self.check(status, data)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["lines"] as? [String] ?? []
    }
    func postLANResult(device: String, downBps: Double, upBps: Double) async throws {
        try await send("POST", "speedtest/lan/result", body: ["device": device, "downBps": downBps, "upBps": upBps])
    }
    /// Request for the LAN download test (the caller streams it and counts bytes)
    func lanDownloadRequest(bytes: Int64) -> URLRequest? {
        guard let u = url("speedtest/lan", query: [("bytes", String(bytes))]) else { return nil }
        var r = URLRequest(url: u)
        r.httpMethod = "GET"
        r.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        r.setValue("1", forHTTPHeaderField: "X-Gigaferry")
        if let token { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return r
    }
    /// LAN upload test: the NAS discards the body and answers how long it took ({ bytes, ms })
    func lanUpload(_ body: Data) async throws -> (bytes: Int64, ms: Double, wall: Double) {
        guard let u = url("speedtest/lan") else { throw NASError.badAddress }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        r.setValue("1", forHTTPHeaderField: "X-Gigaferry")
        if let token { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        r.timeoutInterval = 120
        let t0 = Date()
        do {
            let (data, resp) = try await session.upload(for: r, from: body)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            try Self.check(status, data)
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let bytes = (obj?["bytes"] as? NSNumber)?.int64Value ?? Int64(body.count)
            let ms = (obj?["ms"] as? NSNumber)?.doubleValue ?? 0
            return (bytes, ms, Date().timeIntervalSince(t0))
        } catch let e as URLError {
            throw NASError.unreachable(Self.describe(e, localHost: NASAddress.isLocal(u)))
        }
    }
}

// MARK: - Speed monitor shapes

/// `/api/stats/live` (DASHBOARD.md): nodes, directed links, NAS disk / interface, today's totals
struct NASStatsLive: Decodable {
    struct Node: Decodable { var id: String; var kind: String; var name: String; var accounts: [String]; var type: String = "" }
    var t: Double
    var nodes: [Node]
    var links: [FlowLink]
    var diskRead: Double?, diskWrite: Double?
    var todayDown: Int64?, todayUp: Int64?
    var net: HomeNet?
    var googleQuota: (used: Int64, cap: Int64)?
    var dockUsed: Int64?, dockCap: Int64?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        t = c.num("t")
        var ns: [Node] = []
        if var arr = try? c.nestedUnkeyedContainer(forKey: AnyKey("nodes")) {
            while !arr.isAtEnd {
                guard let n = try? arr.nestedContainer(keyedBy: AnyKey.self) else { _ = try? arr.decode(AnyDecodable.self); continue }
                var accounts: [String] = []
                if let list = n.obj("accounts", [AnyDecodable].self) {
                    accounts = list.compactMap { a -> String? in
                        if let s = a.string { return s }
                        let d = a.dict ?? [:]
                        return (d["account"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? d["email"] as? String ?? d["remote"] as? String ?? d["name"] as? String
                    }
                }
                ns.append(Node(id: n.str("id"), kind: n.str("kind", n.str("type")), name: n.str("name", n.str("label")), accounts: accounts, type: n.str("type")))
            }
        }
        nodes = ns
        links = c.obj("links", [FlowLink].self) ?? []
        if let nas = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("nas")),
           let disk = try? nas.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("disk")), disk.bool("available", true) {
            diskRead = disk.optNum("readBps"); diskWrite = disk.optNum("writeBps")
        }
        if let today = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("today")) {
            todayDown = today.optNum("down").map { Int64($0) }; todayUp = today.optNum("up").map { Int64($0) }
        }
        if let nas = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("nas")),
           let dock = try? nas.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("dock")) {
            dockUsed = dock.optNum("used").map { Int64($0) }; dockCap = dock.optNum("cap").map { Int64($0) }
        }
        if let qs = c.obj("quota", [AnyDecodable].self) {
            for q in qs { if let d = q.dict, (d["remote"] as? String).map({ $0 == "google" || $0.contains("drive") }) ?? true,
                             let u = (d["used"] as? NSNumber)?.int64Value, let cp = (d["cap"] as? NSNumber)?.int64Value { googleQuota = (u, cp); break } }
        }
        if let n = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("net")) { net = Self.decodeNet(n) }
    }

    private static func decodeNet(_ n: KeyedDecodingContainer<AnyKey>) -> HomeNet {
        var h = HomeNet()
        func sub(_ c: KeyedDecodingContainer<AnyKey>?, _ k: String) -> KeyedDecodingContainer<AnyKey>? { try? c?.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey(k)) }
        let wan = sub(n, "wan")
        if let w = sub(wan, "whole") { h.wholeAvailable = w.bool("available"); h.wholeReason = w.optStr("reason"); h.wholeDown = w.num("downBps"); h.wholeUp = w.num("upBps") }
        if let g = sub(wan, "gigaferry") { h.gigaferryDown = g.num("downBps"); h.gigaferryUp = g.num("upBps") }
        let cap = sub(wan, "capacity")
        // Some routers report nonsense (8/4 Mb/s on a gigabit line); the NAS says when it doesn't believe the number
        if let r = sub(cap, "router"), r.bool("plausible", true) { h.capRouterDown = r.optNum("downBps").flatMap { $0 > 0 ? $0 : nil }; h.capRouterUp = r.optNum("upBps").flatMap { $0 > 0 ? $0 : nil } }
        if let t = sub(cap, "speedTest") { h.capSpeedTestDown = t.optNum("downBps").flatMap { $0 > 0 ? $0 : nil }; h.capSpeedTestUp = t.optNum("upBps").flatMap { $0 > 0 ? $0 : nil } }
        if let r = sub(n, "router") { h.routerAvailable = r.bool("available"); h.routerName = r.optStr("name"); h.routerModel = r.optStr("model"); h.routerManufacturer = r.optStr("manufacturer") }
        if let nas = sub(n, "nas") {
            h.nasAvailable = nas.bool("available", true); h.nasScope = nas.str("scope", "host")
            if let t = sub(nas, "total") { h.nasRx = t.num("rxBps"); h.nasTx = t.num("txBps") }
            h.nasLinkBps = nas.optNum("lanCapacityBps").flatMap { $0 > 0 ? $0 : nil }
            if let arr = nas.obj("ifaces", [AnyDecodable].self) {
                h.nasIfaces = arr.compactMap { a in
                    guard let d = a.dict else { return nil }
                    return HomeNet.NIC(name: d["name"] as? String ?? "", kind: d["kind"] as? String ?? "other", rx: (d["rxBps"] as? NSNumber)?.doubleValue ?? 0,
                                       tx: (d["txBps"] as? NSNumber)?.doubleValue ?? 0, linkMbps: (d["linkMbps"] as? NSNumber)?.doubleValue, isDefault: d["default"] as? Bool ?? false)
                }
            }
        }
        if let arr = n.obj("macs", [AnyDecodable].self) {
            h.macs = arr.compactMap { a in
                guard let d = a.dict else { return nil }
                let nics = (d["nics"] as? [[String: Any]] ?? []).map { x in
                    HomeNet.NIC(name: x["name"] as? String ?? "", kind: x["kind"] as? String ?? "other", rx: (x["rx"] as? NSNumber)?.doubleValue ?? 0,
                                tx: (x["tx"] as? NSNumber)?.doubleValue ?? 0, linkMbps: (x["linkMbps"] as? NSNumber)?.doubleValue)
                }
                let t = d["total"] as? [String: Any] ?? [:]
                return HomeNet.MacNet(id: d["id"] as? String ?? "", name: d["name"] as? String ?? "", nics: nics,
                                      rx: (t["rxBps"] as? NSNumber)?.doubleValue ?? 0, tx: (t["txBps"] as? NSNumber)?.doubleValue ?? 0)
            }
        }
        if let o = sub(n, "other") { h.other = (o.num("downBps"), o.num("upBps")) }
        return h
    }
}

/// A running NAS speed test (`POST /api/speedtest`, `GET /api/speedtest/current`)
struct NASSpeedProgress: Decodable, Equatable {
    var id: String, kind: String, phase: String, bytes: Int64, totalBytes: Int64, bps: Double
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        id = c.str("id"); kind = c.str("kind"); phase = c.str("phase")
        bytes = c.int64("bytes"); totalBytes = c.int64("totalBytes"); bps = c.num("bps")
        if id.isEmpty { throw NASError.badResponse(200) }
    }
}

/// Latest speed-test result for a link (`GET /api/speedtest/results`), used as that link's capacity
struct NASSpeedResult {
    var key: String
    var upBps: Double?, downBps: Double?, writeBps: Double?, readBps: Double?
    var at: Date?
    var id: String? = nil
    var target: String? = nil

    /// Accepts `{ "<link>": {…} }` or `[{ "link"|"key"|"target": "<link>", … }]`
    static func decodeMap(_ data: Data) -> [String: NASSpeedResult] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return [:] }
        func one(_ key: String, _ d: [String: Any]) -> NASSpeedResult {
            func n(_ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue }
            return NASSpeedResult(key: key, upBps: n("upBps"), downBps: n("downBps"), writeBps: n("writeBps"), readBps: n("readBps"),
                                  at: NASDate.parse(d["at"] as? String), id: d["id"] as? String, target: d["target"] as? String)
        }
        var out: [String: NASSpeedResult] = [:]
        if let m = obj as? [String: Any] {
            let inner = (m["results"] as? [String: Any]) ?? m
            for (k, v) in inner { if let d = v as? [String: Any] { out[k] = one(k, d) } }
            if let arr = m["results"] as? [[String: Any]] {
                for d in arr { if let k = (d["link"] ?? d["key"] ?? d["target"]) as? String { out[k] = one(k, d) } }
            }
        } else if let arr = obj as? [[String: Any]] {
            for d in arr { if let k = (d["link"] ?? d["key"] ?? d["target"]) as? String { out[k] = one(k, d) } }
        }
        return out
    }
    /// Fresh enough to count as capacity (DASHBOARD.md: < 30 days)
    var isFresh: Bool { at.map { Date().timeIntervalSince($0) < 30 * 86400 } ?? true }
}

/// Any JSON value (lenient decoding of optional shapes)
struct AnyDecodable: Decodable {
    var value: Any?
    var string: String? { value as? String }
    var dict: [String: Any]? { value as? [String: Any] }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = nil }
        else if let b = try? c.decode(Bool.self) { value = b }
        else if let d = try? c.decode(Double.self) { value = d }
        else if let s = try? c.decode(String.self) { value = s }
        else if let a = try? c.decode([AnyDecodable].self) { value = a.map(\.value) }
        else if let o = try? c.decode([String: AnyDecodable].self) { value = o.mapValues { $0.value as Any } }
        else { value = nil }
    }
}
