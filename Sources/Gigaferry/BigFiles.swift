import Foundation
import CommonCrypto
import CryptoKit
import Network

// Byte-level resume for big files to and from Google Drive (gigaferry-nas docs/RESILIENCE.md, "Mac app").
//
// rclone resumes per file: a 400 GB clip interrupted at 399 GB starts again from 0. Files of at least
// `BigFiles.thresholdBytes` (Settings, default 1 GiB) are moved by this engine instead; everything else keeps going
// through rclone.
//   · Upload: Google's resumable-upload protocol. A journal {session URI, size, mtime, offset, MD5 state} is written
//     before the first byte and after every acknowledged chunk; on resume Google is asked what it has and only the rest
//     is sent. The MD5 is computed while streaming and checkpointed with the offset, so the final check (ours ==
//     Drive's md5Checksum) covers every byte without reading the file again.
//   · Download: HTTP Range into "<name>.gfpart", fixed segments on 4 parallel streams; each finished segment is
//     journaled with its CRC-32C (re-checked on resume), an in-order MD5 follows the finished prefix. Finish: MD5 ==
//     Drive's, fsync, atomic rename.
//   · Auth: the remote's token and client from rclone's config; refreshed tokens are written back so rclone and this
//     engine share one sign-in. Tokens and session URIs are never logged.

enum BigFiles {
    /// Files at least this big use this engine (0 = off). Settings → Advanced; GIGAFERRY_BIG_FILE_MB in self-tests.
    static var thresholdBytes: Int64 {
        if isTestDataDir, let s = ProcessInfo.processInfo.environment["GIGAFERRY_BIG_FILE_MB"], let mb = Double(s) { return Int64(mb * 1_048_576) }
        let mb = Prefs.object(forKey: "cf.bigFileMB") as? Int ?? 1024
        return Int64(max(0, mb)) * 1_048_576
    }
    /// Upload chunk (multiple of 256 KiB), default 64 MiB
    static var chunkBytes: Int {
        if isTestDataDir, let s = ProcessInfo.processInfo.environment["GIGAFERRY_BIG_CHUNK_KIB"], let k = Int(s) { return max(256, k / 256 * 256) * 1024 }
        return 64 << 20
    }
    /// Download segment, default 16 MiB
    static var segmentBytes: Int64 {
        if isTestDataDir, let s = ProcessInfo.processInfo.environment["GIGAFERRY_BIG_SEGMENT_KIB"], let k = Int64(s) { return max(64, k) * 1024 }
        return 16 << 20
    }
    static let downloadStreams = 4
    static var journalDir: URL { AppPaths.supportDir.appendingPathComponent("bigfiles", isDirectory: true) }

    /// Self-tests: the in-process fake Drive (FakeDriveServer.swift); only honoured with a test data folder
    nonisolated(unsafe) static var testAPIBase: String?
    static var apiBase: String {
        if isTestDataDir, let u = testAPIBase ?? ProcessInfo.processInfo.environment["GIGAFERRY_DRIVE_API_URL"] { return u.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        return "https://www.googleapis.com"
    }
    static var tokenURL: String {
        if isTestDataDir, let u = testAPIBase.map({ $0 + "/token" }) ?? ProcessInfo.processInfo.environment["GIGAFERRY_DRIVE_TOKEN_URL"] { return u }
        return "https://oauth2.googleapis.com/token"
    }
    /// Where the outage probe connects (host, port)
    static var probeAddress: (String, UInt16) {
        if let u = URL(string: apiBase), let h = u.host { return (h, UInt16(u.port ?? (u.scheme == "http" ? 80 : 443))) }
        return ("www.googleapis.com", 443)
    }
}

// MARK: - MD5 with a checkpointable state (CC_MD5_CTX bytes)

struct MD5State {
    private var ctx = CC_MD5_CTX()
    init() { CC_MD5_Init(&ctx) }
    init?(data: Data) {
        guard data.count == MemoryLayout<CC_MD5_CTX>.size else { return nil }
        var c = CC_MD5_CTX()
        withUnsafeMutableBytes(of: &c) { dst in data.withUnsafeBytes { src in dst.copyMemory(from: src) } }
        ctx = c
    }
    mutating func update(_ d: Data) {
        guard !d.isEmpty else { return }
        d.withUnsafeBytes { p in _ = CC_MD5_Update(&ctx, p.baseAddress, CC_LONG(p.count)) }
    }
    mutating func update(_ p: UnsafeRawBufferPointer) { guard p.count > 0 else { return }; _ = CC_MD5_Update(&ctx, p.baseAddress, CC_LONG(p.count)) }
    var data: Data { withUnsafeBytes(of: ctx) { Data($0) } }
    var hex: String {
        var c = ctx
        var out = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        CC_MD5_Final(&out, &c)
        return out.map { String(format: "%02x", $0) }.joined()
    }
    /// Feed `count` bytes of a file from `offset` (re-reading what Google already has; nothing is sent)
    mutating func feed(path: String, from offset: Int64, count: Int64) throws {
        guard count > 0 else { return }
        let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(offset))
        var left = count
        while left > 0 {
            let n = Int(min(left, 8 << 20))
            guard let d = try h.read(upToCount: n), !d.isEmpty else { throw BigError.sourceGone(path) }
            update(d)
            left -= Int64(d.count)
        }
    }
}

// MARK: - Errors (classified so the queue can say what's happening in plain words)

enum BigError: Error, LocalizedError, Equatable {
    case network(String)                 // unreachable / DNS / timeout / reset: wait, don't use up attempts
    case busy(Int, String)               // 5xx / 429 / rate limits after a few quick retries
    case auth                            // sign-in rejected (refresh failed)
    case dailyCap                        // Google's 750 GB/day
    case storageFull
    case sourceGone(String)              // the file (or its card) went away
    case sourceRead(String)              // I/O error reading the source
    case diskFull(Int64)                 // downloads: bytes still needed
    case md5Mismatch(String, String)
    case api(Int, String, String)        // status, reason, message
    case notFound(String)
    case canceled

    var errorDescription: String? {
        switch self {
        case .network(let m): return L("网络断开：", "Network dropped: ") + m
        case .busy(let s, let m): return "Google Drive busy (\(s)): " + m
        case .auth: return L("Google Drive 授权失效，需要重新连接", "Google Drive authorization failed — reconnect needed")
        case .dailyCap: return L("已达 Google 每日上传上限（约 750GB/天）", "Hit Google's daily upload limit (~750GB/day)")
        case .storageFull: return "googleapi: Error 403: The user's Drive storage quota has been exceeded., storageQuotaExceeded"
        case .sourceGone(let p): return L("找不到来源：", "Source not found: ") + p
        case .sourceRead(let m): return "input/output error: " + m
        case .diskFull(let n): return L("磁盘空间不够，还需要大约 ", "Not enough disk space — needs about ") + Format.bytes(n)
        case .md5Mismatch(let a, let b): return L("校验不一致（MD5 \(a) ≠ \(b)）", "Checksum mismatch (MD5 \(a) ≠ \(b))")
        case .api(let s, let r, let m): return "googleapi: Error \(s): \(m), \(r)"
        case .notFound(let m): return "googleapi: Error 404: File not found: " + m + ", notFound"
        case .canceled: return "context canceled"
        }
    }
}

// MARK: - Sign-in: the remote's token from rclone's config (written back after a refresh)

struct DriveToken: Codable, Equatable {
    var access_token: String
    var token_type: String?
    var refresh_token: String
    var expiry: String?
    var expiryDate: Date? { expiry.flatMap { Format.parseModTime($0) } }
}

protocol DriveTokenStore: Sendable {
    func load() async throws -> (token: DriveToken, clientID: String, clientSecret: String)
    func save(_ token: DriveToken) async
}

/// The app's store: rclone rc config/get + config/update on the running engine
struct RcloneTokenStore: DriveTokenStore, @unchecked Sendable {
    let remote: String
    let client: RCClient
    let rclonePath: String?

    /// rclone's own Google client (used when the remote has no client_id); the secret is revealed by rclone itself
    static let rcloneClientID = "202264815644.apps.googleusercontent.com"
    static let rcloneObscuredSecret = "eX8GpZTVx3vxMWVkuuBdDWmAUE6rGhTwVrvG9GhllYccSdj2-mvHVg"

    func load() async throws -> (token: DriveToken, clientID: String, clientSecret: String) {
        let cfg = try await client.call("config/get", ["name": remote], timeout: 20)
        guard let t = cfg["token"] as? String, let d = t.data(using: .utf8), let tok = try? JSONDecoder().decode(DriveToken.self, from: d) else { throw BigError.auth }
        var id = cfg["client_id"] as? String ?? "", secret = cfg["client_secret"] as? String ?? ""
        if id.isEmpty {
            id = Self.rcloneClientID
            secret = Self.reveal(Self.rcloneObscuredSecret, rclone: rclonePath) ?? ""
        }
        return (tok, id, secret)
    }
    func save(_ token: DriveToken) async {
        guard let d = try? JSONEncoder().encode(token), let s = String(data: d, encoding: .utf8) else { return }
        _ = try? await client.call("config/update", ["name": remote, "parameters": ["token": s], "opt": ["nonInteractive": true, "obscure": false, "noObscure": true]], timeout: 20)
    }
    static func reveal(_ obscured: String, rclone: String?) -> String? {
        guard let rclone else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rclone)
        p.arguments = ["reveal", obscured]
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = Pipe()
        p.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("RCLONE_") }
        guard (try? p.run()) != nil else { return nil }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Self-tests: a JSON file {token, client_id, client_secret}
struct FileTokenStore: DriveTokenStore {
    let url: URL
    func load() async throws -> (token: DriveToken, clientID: String, clientSecret: String) {
        guard let d = try? Data(contentsOf: url), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let t = o["token"] as? String, let tok = try? JSONDecoder().decode(DriveToken.self, from: Data(t.utf8)) else { throw BigError.auth }
        return (tok, o["client_id"] as? String ?? "", o["client_secret"] as? String ?? "")
    }
    func save(_ token: DriveToken) async {
        guard var o = (try? Data(contentsOf: url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
              let d = try? JSONEncoder().encode(token) else { return }
        o["token"] = String(data: d, encoding: .utf8)
        if let out = try? JSONSerialization.data(withJSONObject: o) { BigJournal.atomicWrite(out, to: url) }
    }
}

// MARK: - A small Google Drive v3 client

struct DriveFile: Decodable, Equatable {
    var id: String
    var name: String
    var mimeType: String?
    var size: Int64?
    var md5Checksum: String?
    var modifiedTime: String?
    var parents: [String]?
    var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }
    enum K: String, CodingKey { case id, name, mimeType, size, md5Checksum, modifiedTime, parents }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        mimeType = try? c.decode(String.self, forKey: .mimeType)
        if let s = try? c.decode(String.self, forKey: .size) { size = Int64(s) } else { size = try? c.decode(Int64.self, forKey: .size) }
        md5Checksum = try? c.decode(String.self, forKey: .md5Checksum)
        modifiedTime = try? c.decode(String.self, forKey: .modifiedTime)
        parents = try? c.decode([String].self, forKey: .parents)
    }
}

/// Never follows redirects: Google's "308 Resume Incomplete" is an answer, not a redirect
private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

actor DriveClient {
    let store: DriveTokenStore
    let apiBase: String
    let tokenURL: String
    private var token: DriveToken?
    private var clientID = "", clientSecret = ""
    private var expiry: Date = .distantPast
    let session: URLSession
    static let fileFields = "id,name,mimeType,size,md5Checksum,modifiedTime,parents"

    init(store: DriveTokenStore, apiBase: String = BigFiles.apiBase, tokenURL: String = BigFiles.tokenURL) {
        self.store = store; self.apiBase = apiBase; self.tokenURL = tokenURL
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.urlCache = nil
        cfg.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)
    }

    private func accessToken(force: Bool) async throws -> String {
        if token == nil {
            let l = try await store.load()
            token = l.token; clientID = l.clientID; clientSecret = l.clientSecret
            expiry = l.token.expiryDate ?? .distantPast
        }
        guard var tok = token else { throw BigError.auth }
        if !force && !tok.access_token.isEmpty && expiry.timeIntervalSinceNow > 60 { return tok.access_token }
        // Refresh
        guard let u = URL(string: tokenURL) else { throw BigError.auth }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
        r.httpBody = Data("grant_type=refresh_token&refresh_token=\(enc(tok.refresh_token))&client_id=\(enc(clientID))&client_secret=\(enc(clientSecret))".utf8)
        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(for: r) } catch { throw Self.classify(error) }
        let st = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard st < 400, let at = o["access_token"] as? String, !at.isEmpty else {
            if st >= 500 || st == 429 { throw BigError.busy(st, "token refresh") }
            throw BigError.auth
        }
        let ttl = (o["expires_in"] as? NSNumber)?.doubleValue ?? 3599
        tok.access_token = at
        if let rt = o["refresh_token"] as? String, !rt.isEmpty { tok.refresh_token = rt }
        if let tt = o["token_type"] as? String { tok.token_type = tt }
        expiry = Date().addingTimeInterval(ttl)
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        tok.expiry = iso.string(from: expiry)
        token = tok
        await store.save(tok)   // rclone uses the same sign-in from now on
        return at
    }

    static func classify(_ e: Error) -> BigError {
        if let b = e as? BigError { return b }
        if e is CancellationError { return .canceled }
        if let u = e as? URLError {
            if u.code == .cancelled { return .canceled }
            return .network(u.localizedDescription)
        }
        let ns = e as NSError
        if ns.domain == NSPOSIXErrorDomain { return .network(ns.localizedDescription) }
        return .network(e.localizedDescription)
    }

    static func apiError(_ status: Int, _ data: Data) -> BigError {
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let err = o?["error"] as? [String: Any]
        let msg = err?["message"] as? String ?? HTTPURLResponse.localizedString(forStatusCode: status)
        let reason = ((err?["errors"] as? [[String: Any]])?.first?["reason"] as? String) ?? ""
        let lower = msg.lowercased()
        if reason == "storageQuotaExceeded" || (reason == "quotaExceeded" && lower.contains("storage")) { return .storageFull }
        if reason == "uploadLimitExceeded" || (status == 403 && reason == "userRateLimitExceeded" && lower.contains("upload")) { return .dailyCap }
        if status == 404 { return .notFound(msg) }
        if status == 429 || status >= 500 || ["rateLimitExceeded", "userRateLimitExceeded", "backendError"].contains(reason) { return .busy(status, msg) }
        return .api(status, reason, msg)
    }

    /// One request with the token; a 401 refreshes and retries once. Returns body + response (any status).
    func send(_ make: () -> URLRequest, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0..<2 {
            let at = try await accessToken(force: attempt > 0)
            var r = make()
            r.setValue("Bearer " + at, forHTTPHeaderField: "Authorization")
            let data: Data, resp: URLResponse
            do {
                if let body { (data, resp) = try await session.upload(for: r, from: body) } else { (data, resp) = try await session.data(for: r) }
            } catch { throw Self.classify(error) }
            guard let h = resp as? HTTPURLResponse else { throw BigError.network("no HTTP answer") }
            if h.statusCode == 401 && attempt == 0 { continue }
            if h.statusCode == 401 { throw BigError.auth }
            return (data, h)
        }
        throw BigError.auth
    }

    /// Busy answers are retried a few times with exponential backoff and jitter before giving up the run
    func withBusyRetries<T>(_ body: () async throws -> T) async throws -> T {
        var delay = 1.0
        for attempt in 0..<6 {
            do { return try await body() } catch BigError.busy(let s, let m) {
                if attempt == 5 { throw BigError.busy(s, m) }
                try await Task.sleep(nanoseconds: UInt64(delay * (0.8 + Double.random(in: 0...0.4)) * 1e9))
                delay = min(32, delay * 2)
            }
        }
        throw BigError.busy(0, "")
    }

    func url(_ path: String, _ q: [(String, String)]) -> URL {
        var c = URLComponents(string: apiBase + path)!
        c.queryItems = q.map { URLQueryItem(name: $0.0, value: $0.1) }
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    func getFile(_ id: String) async throws -> DriveFile {
        try await withBusyRetries {
            let u = url("/drive/v3/files/" + (id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id), [("supportsAllDrives", "true"), ("fields", Self.fileFields)])
            let (d, h) = try await send { URLRequest(url: u) }
            guard h.statusCode < 300 else { throw Self.apiError(h.statusCode, d) }
            return try JSONDecoder().decode(DriveFile.self, from: d)
        }
    }

    static func qEscape(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") }

    func children(_ parent: String, name: String?, driveID: String?) async throws -> [DriveFile] {
        var q = "'\(Self.qEscape(parent))' in parents and trashed = false"
        if let name { q += " and name = '\(Self.qEscape(name))'" }
        var items: [(String, String)] = [("q", q), ("fields", "nextPageToken,files(\(Self.fileFields))"), ("pageSize", "1000"),
                                         ("supportsAllDrives", "true"), ("includeItemsFromAllDrives", "true")]
        if let driveID { items += [("corpora", "drive"), ("driveId", driveID)] }
        var out: [DriveFile] = []
        var page: String?
        repeat {
            let u = url("/drive/v3/files", items + (page.map { [("pageToken", $0)] } ?? []))
            let (d, h) = try await withBusyRetries { () -> (Data, HTTPURLResponse) in
                let r = try await send { URLRequest(url: u) }
                if r.1.statusCode >= 500 || r.1.statusCode == 429 { throw Self.apiError(r.1.statusCode, r.0) }
                return r
            }
            guard h.statusCode < 300 else { throw Self.apiError(h.statusCode, d) }
            let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
            if let arr = o["files"], let fd = try? JSONSerialization.data(withJSONObject: arr) { out += (try? JSONDecoder().decode([DriveFile].self, from: fd)) ?? [] }
            page = o["nextPageToken"] as? String
        } while page != nil
        return out
    }

    func createFolder(_ parent: String, _ name: String) async throws -> DriveFile {
        try await withBusyRetries {
            let u = url("/drive/v3/files", [("supportsAllDrives", "true"), ("fields", Self.fileFields)])
            let body = try JSONSerialization.data(withJSONObject: ["name": name, "parents": [parent], "mimeType": "application/vnd.google-apps.folder"])
            let (d, h) = try await send({
                var r = URLRequest(url: u); r.httpMethod = "POST"; r.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type"); return r
            }, body: body)
            guard h.statusCode < 300 else { throw Self.apiError(h.statusCode, d) }
            return try JSONDecoder().decode(DriveFile.self, from: d)
        }
    }

    /// Folder id of "a/b/c" under `root` (created when missing and `create`)
    func resolve(root: String, driveID: String?, path: String, create: Bool) async throws -> String {
        var cur = root
        for part in path.split(separator: "/").map(String.init) where !part.isEmpty {
            let kids = try await children(cur, name: part, driveID: driveID).filter(\.isFolder)
            if let k = kids.first { cur = k.id; continue }
            guard create else { throw BigError.notFound(part) }
            cur = try await createFolder(cur, part).id
        }
        return cur
    }

    func update(_ id: String, name: String? = nil, addParent: String? = nil, removeParent: String? = nil, trashed: Bool? = nil) async throws {
        var q: [(String, String)] = [("supportsAllDrives", "true")]
        if let addParent { q.append(("addParents", addParent)) }
        if let removeParent { q.append(("removeParents", removeParent)) }
        let u = url("/drive/v3/files/" + id, q)
        var m: [String: Any] = [:]
        if let name { m["name"] = name }
        if let trashed { m["trashed"] = trashed }
        let body = try JSONSerialization.data(withJSONObject: m)
        try await withBusyRetries {
            let (d, h) = try await send({
                var r = URLRequest(url: u); r.httpMethod = "PATCH"; r.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type"); return r
            }, body: body)
            guard h.statusCode < 300 else { throw Self.apiError(h.statusCode, d) }
        }
    }

    // Resumable uploads

    func startUpload(parent: String, name: String, size: Int64, mtime: Date?) async throws -> String {
        try await withBusyRetries {
            let u = url("/upload/drive/v3/files", [("uploadType", "resumable"), ("supportsAllDrives", "true"), ("fields", Self.fileFields)])
            var meta: [String: Any] = ["name": name, "parents": [parent]]
            if let mtime {
                let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                meta["modifiedTime"] = iso.string(from: mtime)
            }
            let body = try JSONSerialization.data(withJSONObject: meta)
            let (d, h) = try await send({
                var r = URLRequest(url: u); r.httpMethod = "POST"
                r.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
                r.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
                r.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
                return r
            }, body: body)
            guard h.statusCode < 300 else { throw Self.apiError(h.statusCode, d) }
            guard let loc = h.value(forHTTPHeaderField: "Location"), !loc.isEmpty else { throw BigError.api(h.statusCode, "", "no upload session URI") }
            return loc
        }
    }

    enum SessionAnswer { case committed(Int64), done(DriveFile), gone }

    static func committed(_ h: HTTPURLResponse) -> Int64 {
        guard let r = h.value(forHTTPHeaderField: "Range"), let i = r.lastIndex(of: "-"), let n = Int64(r[r.index(after: i)...]) else { return 0 }
        return n + 1
    }
    static func answer(_ d: Data, _ h: HTTPURLResponse) throws -> SessionAnswer {
        switch h.statusCode {
        case 308: return .committed(committed(h))
        case 200, 201: return .done(try JSONDecoder().decode(DriveFile.self, from: d))
        case 404, 410: return .gone
        default: throw apiError(h.statusCode, d)
        }
    }

    /// Ask what the session has (PUT, Content-Range: bytes */size)
    func query(_ uri: String, size: Int64) async throws -> SessionAnswer {
        guard let u = URL(string: uri) else { return .gone }
        return try await withBusyRetries {
            let (d, h) = try await send({
                var r = URLRequest(url: u); r.httpMethod = "PUT"
                r.setValue("bytes */\(size)", forHTTPHeaderField: "Content-Range"); r.setValue("0", forHTTPHeaderField: "Content-Length")
                return r
            }, body: Data())
            return try Self.answer(d, h)
        }
    }

    func put(_ uri: String, _ data: Data, at start: Int64, size: Int64) async throws -> SessionAnswer {
        guard let u = URL(string: uri) else { return .gone }
        let (d, h) = try await send({
            var r = URLRequest(url: u); r.httpMethod = "PUT"
            r.setValue("bytes \(start)-\(start + Int64(data.count) - 1)/\(size)", forHTTPHeaderField: "Content-Range")
            r.timeoutInterval = 300
            return r
        }, body: data)
        return try Self.answer(d, h)
    }

    /// A ranged download request (the caller streams it)
    func mediaRequest(_ id: String, from start: Int64, to end: Int64) async throws -> URLRequest {
        let at = try await accessToken(force: false)
        var r = URLRequest(url: url("/drive/v3/files/" + id, [("alt", "media"), ("supportsAllDrives", "true")]))
        r.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        r.setValue("Bearer " + at, forHTTPHeaderField: "Authorization")
        r.timeoutInterval = 60
        return r
    }
    func refreshNow() async throws { _ = try await accessToken(force: true) }
}

// MARK: - Journals (temp → fsync → rename → fsync directory)

enum BigJournal {
    static func key(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() }
    static func url(_ key: String) -> URL { BigFiles.journalDir.appendingPathComponent(key + ".json") }

    static func atomicWrite(_ data: Data, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent("." + url.lastPathComponent + ".tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return }
        data.withUnsafeBytes { p in _ = write(fd, p.baseAddress, p.count) }
        fsync(fd); close(fd)
        rename(tmp.path, url.path)
        let dfd = open(dir.path, O_RDONLY)
        if dfd >= 0 { fsync(dfd); close(dfd) }
    }
    static func save<T: Encodable>(_ v: T, key: String) {
        guard let d = try? JSONEncoder().encode(v) else { return }
        atomicWrite(d, to: url(key))
    }
    static func load<T: Decodable>(_ t: T.Type, key: String) -> T? {
        (try? Data(contentsOf: url(key))).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    static func remove(_ key: String) { try? FileManager.default.removeItem(at: url(key)) }
}

/// What happened across interruptions (shown on the job row and kept in History)
struct ResumeInfo: Codable, Equatable {
    var interruptions = 0
    var bytesSaved: Int64 = 0      // bytes that were not sent / fetched again thanks to resuming
    var resent: Int64 = 0          // bytes sent again (an unacknowledged tail; < 1 chunk per interruption)
    var notes: [String] = []
    mutating func note(_ s: String) { notes.append(s); if notes.count > 8 { notes.removeFirst(notes.count - 8) } }
}

// MARK: - Upload

struct BigUploadSpec: Codable, Equatable {
    var key: String                // journal key (the job / file identity)
    var source: String
    var parentPath: String         // folder under the root, created when missing
    var root: String               // "root", a Shared drive id, or root_folder_id
    var driveID: String?
    var name: String
    var conflict: String           // moveAside | renameOld | overwrite | skip
    var replacedPath: String?      // moveAside: "_Gigaferry-replaced/<stamp>/<path>" from the root
}

struct UploadJournal: Codable {
    var source: String
    var size: Int64
    var mtime: Double
    var parentID: String
    var name: String
    var sessionURI: String
    var offset: Int64
    var md5: Data
    var info: ResumeInfo
    var oldFileID: String? = nil   // overwrite: the replaced file, trashed after the new one is complete
}

struct BigResult: Equatable {
    var fileID: String
    var md5: String
    var bytes: Int64
    var skipped = false
    var info: ResumeInfo
}

enum BigUploader {
    /// Upload one file, resuming from its journal. `progress(committed, total)` after every acknowledged chunk.
    static func run(_ spec: BigUploadSpec, drive: DriveClient, progress: @escaping @Sendable (Int64, Int64, ResumeInfo) -> Void) async throws -> BigResult {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: spec.source), let size = (attrs[.size] as? NSNumber)?.int64Value else {
            throw BigError.sourceGone(spec.source)
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        var j: UploadJournal
        var info = ResumeInfo()
        if var old = BigJournal.load(UploadJournal.self, key: spec.key) {
            info = old.info
            if old.size != size || abs(old.mtime - mtime) > 1 {
                info.note(L("文件在中断后被改过，从头上传", "The file changed since the interruption — started again"))
                BigJournal.remove(spec.key)
                return try await fresh(spec, size: size, mtime: mtime, info: info, drive: drive, progress: progress)
            }
            // Ask Google what it has
            info.interruptions += 1
            let ans = try await drive.query(old.sessionURI, size: size)
            switch ans {
            case .gone:
                info.note(L("Google 的上传会话已过期（约一周），从头开始", "Google's upload session had expired (about a week) — started again"))
                info.resent += old.offset
                BigJournal.remove(spec.key)
                return try await fresh(spec, size: size, mtime: mtime, info: info, drive: drive, progress: progress, oldFileID: old.oldFileID)
            case .done(let f):
                var m = MD5State(data: old.md5) ?? MD5State()
                if old.offset < size { try m.feed(path: spec.source, from: old.offset, count: size - old.offset) }
                info.bytesSaved += size
                info.note(L("Google 已经收到整个文件，没有重传任何字节", "Google already had the whole file — nothing was sent again"))
                old.info = info
                return try await finish(spec, f, md5: m.hex, journal: old, drive: drive)
            case .committed(let c):
                var m = MD5State(data: old.md5) ?? MD5State()
                if c > old.offset {
                    try m.feed(path: spec.source, from: old.offset, count: c - old.offset)   // re-read, not re-sent
                } else if c < old.offset {
                    m = MD5State(); try m.feed(path: spec.source, from: 0, count: c)
                }
                old.offset = c; old.md5 = m.data
                info.bytesSaved += c
                info.note(c > 0 ? L("从 \(Format.bytes(c)) 处继续，已上传的部分没有重传", "Resumed at \(Format.bytes(c)) — nothing already uploaded was sent again")
                                : L("从头继续（Google 还没收到任何字节）", "Resumed from the start (Google had no bytes yet)"))
                old.info = info
                BigJournal.save(old, key: spec.key)
                j = old
            }
        } else {
            return try await fresh(spec, size: size, mtime: mtime, info: info, drive: drive, progress: progress)
        }
        return try await send(spec, journal: j, drive: drive, progress: progress)
    }

    /// A new upload: duplicate check, same-name rule, a session journaled before the first byte
    private static func fresh(_ spec: BigUploadSpec, size: Int64, mtime: Double, info: ResumeInfo, drive: DriveClient,
                              progress: @escaping @Sendable (Int64, Int64, ResumeInfo) -> Void, oldFileID: String? = nil) async throws -> BigResult {
        var info = info
        let parent = try await drive.resolve(root: spec.root, driveID: spec.driveID, path: spec.parentPath, create: true)
        var oldID = oldFileID
        let same = try await drive.children(parent, name: spec.name, driveID: spec.driveID).filter { !$0.isFolder }
        if !same.isEmpty {
            // Same size: is it the same file? (MD5 of the local file — reading it, not uploading it)
            if let twin = same.first(where: { $0.size == size && $0.md5Checksum != nil }) {
                var m = MD5State(); try m.feed(path: spec.source, from: 0, count: size)
                if m.hex == twin.md5Checksum?.lowercased() {
                    info.note(L("Google Drive 上已有完全相同的文件，没有重复上传", "Already on Google Drive (same size and MD5) — nothing uploaded"))
                    info.bytesSaved += size
                    BigJournal.remove(spec.key)
                    return BigResult(fileID: twin.id, md5: m.hex, bytes: size, skipped: true, info: info)
                }
            }
            switch spec.conflict {
            case "skip":
                info.note(L("Google Drive 上已有同名文件，按设置跳过", "A file with this name is already on Google Drive — skipped, as set"))
                return BigResult(fileID: same[0].id, md5: "", bytes: 0, skipped: true, info: info)
            case "renameOld":
                let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"; f.locale = Locale(identifier: "en_US_POSIX")
                let ext = (spec.name as NSString).pathExtension, base = (spec.name as NSString).deletingPathExtension
                for o in same { try await drive.update(o.id, name: base + " (old \(f.string(from: Date())))" + (ext.isEmpty ? "" : "." + ext)) }
            case "overwrite":
                oldID = same.first?.id   // trashed once the new copy is complete
            default:   // moveAside
                if let rp = spec.replacedPath {
                    let safe = try await drive.resolve(root: spec.root, driveID: spec.driveID, path: rp, create: true)
                    for o in same { try await drive.update(o.id, addParent: safe, removeParent: parent) }
                }
            }
        }
        let uri = try await drive.startUpload(parent: parent, name: spec.name, size: size, mtime: mtime > 0 ? Date(timeIntervalSince1970: mtime) : nil)
        let j = UploadJournal(source: spec.source, size: size, mtime: mtime, parentID: parent, name: spec.name, sessionURI: uri,
                              offset: 0, md5: MD5State().data, info: info, oldFileID: oldID)
        BigJournal.save(j, key: spec.key)   // before the first byte
        return try await send(spec, journal: j, drive: drive, progress: progress)
    }

    private static func send(_ spec: BigUploadSpec, journal: UploadJournal, drive: DriveClient,
                             progress: @escaping @Sendable (Int64, Int64, ResumeInfo) -> Void) async throws -> BigResult {
        var j = journal
        var m = MD5State(data: j.md5) ?? MD5State()
        let chunk = BigFiles.chunkBytes
        let h: FileHandle
        do { h = try FileHandle(forReadingFrom: URL(fileURLWithPath: spec.source)) } catch { throw BigError.sourceGone(spec.source) }
        defer { try? h.close() }
        progress(j.offset, j.size, j.info)
        var busy = 0
        while true {
            try Task.checkCancellation()
            let n = Int(min(Int64(chunk), j.size - j.offset))
            let data: Data
            do {
                try h.seek(toOffset: UInt64(j.offset))
                data = try h.read(upToCount: n) ?? Data()
            } catch {
                throw FileManager.default.fileExists(atPath: spec.source) ? BigError.sourceRead(error.localizedDescription) : BigError.sourceGone(spec.source)
            }
            if data.count != n {
                throw FileManager.default.fileExists(atPath: spec.source) ? BigError.sourceRead("short read") : BigError.sourceGone(spec.source)
            }
            let ans: DriveClient.SessionAnswer
            do {
                ans = try await drive.put(j.sessionURI, data, at: j.offset, size: j.size)
                busy = 0
            } catch BigError.busy(let s, let msg) {
                busy += 1
                if busy >= 6 { throw BigError.busy(s, msg) }
                try await Task.sleep(nanoseconds: UInt64(min(32, pow(2, Double(busy - 1))) * (0.8 + Double.random(in: 0...0.4)) * 1e9))
                // What did the broken attempt commit?
                if case .committed(let c) = try await drive.query(j.sessionURI, size: j.size), c > j.offset {
                    m.update(data.prefix(Int(c - j.offset))); j.offset = c; j.md5 = m.data
                    BigJournal.save(j, key: spec.key)
                }
                continue
            } catch BigError.network(let msg) {
                // A dropped connection mid-chunk: ask the session what arrived (a few quick tries), else wait outside
                var synced = false
                for t in 0..<3 {
                    try await Task.sleep(nanoseconds: UInt64((0.5 + Double(t)) * 1e9))
                    guard let a = try? await drive.query(j.sessionURI, size: j.size) else { continue }
                    if case .committed(let c) = a {
                        if c > j.offset { m.update(data.prefix(Int(min(Int64(data.count), c - j.offset)))); j.info.resent += Int64(data.count) - min(Int64(data.count), c - j.offset); j.offset = min(j.offset + Int64(data.count), c); j.md5 = m.data; BigJournal.save(j, key: spec.key) }
                        else { j.info.resent += Int64(data.count) }
                        progress(j.offset, j.size, j.info)
                        synced = true
                    } else if case .done(let f) = a {
                        m.update(data.prefix(Int(j.size - j.offset))); j.offset = j.size; j.md5 = m.data
                        BigJournal.save(j, key: spec.key)
                        return try await finish(spec, f, md5: m.hex, journal: j, drive: drive)
                    }
                    break
                }
                if !synced { throw BigError.network(msg) }
                continue
            }
            switch ans {
            case .gone:
                throw BigError.api(404, "sessionGone", "upload session expired")   // resume starts a new one
            case .committed(let c):
                if c > j.offset {
                    let used = Int(min(Int64(data.count), c - j.offset))
                    m.update(data.prefix(used))
                    if used < data.count { j.info.resent += Int64(data.count - used) }   // sent again next round
                    j.offset = j.offset + Int64(used)
                } else {
                    j.info.resent += Int64(data.count)
                }
                j.md5 = m.data
                BigJournal.save(j, key: spec.key)
                progress(j.offset, j.size, j.info)
            case .done(let f):
                m.update(data.prefix(Int(j.size - j.offset)))
                j.offset = j.size; j.md5 = m.data
                BigJournal.save(j, key: spec.key)
                progress(j.size, j.size, j.info)
                return try await finish(spec, f, md5: m.hex, journal: j, drive: drive)
            }
        }
    }

    private static func finish(_ spec: BigUploadSpec, _ f: DriveFile, md5: String, journal: UploadJournal, drive: DriveClient) async throws -> BigResult {
        var f = f
        if f.md5Checksum == nil { f = (try? await drive.getFile(f.id)) ?? f }
        guard let theirs = f.md5Checksum?.lowercased(), theirs == md5 else {
            _ = try? await drive.update(f.id, trashed: true)
            BigJournal.remove(spec.key)
            throw BigError.md5Mismatch(md5, f.md5Checksum ?? "?")
        }
        if let old = journal.oldFileID, old != f.id { _ = try? await drive.update(old, trashed: true) }
        BigJournal.remove(spec.key)
        return BigResult(fileID: f.id, md5: md5, bytes: journal.size, info: journal.info)
    }
}

// MARK: - Download

struct BigDownloadSpec: Codable, Equatable {
    var key: String
    var fileID: String
    var dest: String               // the final local path
}

struct DownloadJournal: Codable {
    var fileID: String
    var size: Int64
    var md5: String
    var modifiedTime: String
    var segment: Int64
    var done: [Int: UInt32]        // finished segment → CRC-32C
    var prefix: Int                 // segments covered by the in-order MD5
    var md5State: Data
    var info: ResumeInfo
}

/// Writes one segment's body at its offset (pwrite), CRC as it goes
private final class SegmentSink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let fd: Int32
    var offset: Int64
    let end: Int64
    var crc: UInt32 = 0
    var crcInv: UInt32 = 0xFFFF_FFFF
    var status = 0
    private var cont: CheckedContinuation<Void, Error>?
    private let lock = NSLock()
    let progress: @Sendable (Int64) -> Void
    var writeError: Int32 = 0

    init(fd: Int32, start: Int64, end: Int64, crcState: UInt32 = 0xFFFF_FFFF, progress: @escaping @Sendable (Int64) -> Void) {
        self.fd = fd; offset = start; self.end = end; crcInv = crcState; self.progress = progress
    }

    func run(_ r: URLRequest) async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.urlCache = nil
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        defer { s.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock(); cont = c; lock.unlock()
                s.dataTask(with: r).resume()
            }
        } onCancel: { s.invalidateAndCancel() }
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(status == 206 ? .allow : .cancel)
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        data.withUnsafeBytes { p in
            guard let b = p.baseAddress else { return }
            var left = p.count, at = 0
            while left > 0 {
                let w = pwrite(fd, b + at, left, off_t(offset + Int64(at)))
                if w <= 0 { writeError = errno; dataTask.cancel(); return }
                left -= w; at += w
            }
        }
        crcInv = ~CRC32C.checksum(data, seed: ~crcInv)
        offset += Int64(data.count)
        progress(Int64(data.count))
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        crc = ~crcInv
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        guard let c else { return }
        if writeError == ENOSPC { c.resume(throwing: BigError.diskFull(0)); return }
        if writeError != 0 { c.resume(throwing: BigError.sourceRead(String(cString: strerror(writeError)))); return }
        if status == 401 { c.resume(throwing: BigError.auth); return }
        if status == 404 { c.resume(throwing: BigError.notFound("file")); return }
        if status == 429 || status >= 500 { c.resume(throwing: BigError.busy(status, "download")); return }
        if status != 206 && status != 0 { c.resume(throwing: BigError.api(status, "", "download")); return }
        if let error { c.resume(throwing: DriveClient.classify(error)); return }
        if offset != end + 1 { c.resume(throwing: BigError.network("connection closed early")); return }
        c.resume()
    }
}

enum BigDownloader {
    static func partPath(_ dest: String) -> String { dest + ".gfpart" }

    static func run(_ spec: BigDownloadSpec, drive: DriveClient, progress: @escaping @Sendable (Int64, Int64, ResumeInfo) -> Void) async throws -> BigResult {
        let meta = try await drive.getFile(spec.fileID)
        guard let size = meta.size, let md5 = meta.md5Checksum?.lowercased() else { throw BigError.api(0, "", "no size / md5 for this file") }
        let part = partPath(spec.dest)
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (spec.dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var j: DownloadJournal
        if var old = BigJournal.load(DownloadJournal.self, key: spec.key), fm.fileExists(atPath: part) {
            if old.size != size || old.md5 != md5 || old.modifiedTime != (meta.modifiedTime ?? "") {
                var info = old.info
                info.note(L("Google Drive 上的文件在中断后变了，重新下载", "The file on Google Drive changed since — downloading it again"))
                try? fm.removeItem(atPath: part)
                old = DownloadJournal(fileID: spec.fileID, size: size, md5: md5, modifiedTime: meta.modifiedTime ?? "", segment: BigFiles.segmentBytes,
                                      done: [:], prefix: 0, md5State: MD5State().data, info: info)
            } else {
                old.info.interruptions += 1
                // Re-check every finished segment (power loss / a damaged byte → that segment is fetched again)
                var bad = 0
                for (i, crc) in old.done {
                    let (s, e) = range(i, old)
                    if (try? crcOf(part, s, e - s + 1)) != crc { old.done[i] = nil; bad += 1; if i < old.prefix { old.prefix = i; old.md5State = Data() } }
                }
                if old.md5State.isEmpty || MD5State(data: old.md5State) == nil {   // rebuild the in-order MD5 from what's verified
                    var m = MD5State(); var p = 0
                    while old.done[p] != nil { let (s, e) = range(p, old); try m.feed(path: part, from: s, count: e - s + 1); p += 1 }
                    old.prefix = p; old.md5State = m.data
                }
                let have = old.done.keys.reduce(Int64(0)) { let (s, e) = range($1, old); return $0 + e - s + 1 }
                old.info.bytesSaved += have
                old.info.note(have > 0 ? L("从 \(Format.bytes(have)) 处继续，已下载的部分没有重下", "Resumed with \(Format.bytes(have)) already here — nothing already downloaded was fetched again")
                                       : L("从头继续", "Resumed from the start"))
                if bad > 0 { old.info.note(L("\(bad) 段数据损坏，已重新下载", "\(bad) damaged segment(s) fetched again")) }
            }
            j = old
        } else {
            try? fm.removeItem(atPath: part)
            j = DownloadJournal(fileID: spec.fileID, size: size, md5: md5, modifiedTime: meta.modifiedTime ?? "", segment: BigFiles.segmentBytes,
                                done: [:], prefix: 0, md5State: MD5State().data, info: ResumeInfo())
        }
        // Free space (what's still missing)
        let missing = j.size - j.done.keys.reduce(Int64(0)) { let (s, e) = range($1, j); return $0 + e - s + 1 }
        if let free = (try? URL(fileURLWithPath: (spec.dest as NSString).deletingLastPathComponent).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
           free < missing + 200_000_000 {
            throw BigError.diskFull(missing + 200_000_000 - free)
        }
        BigJournal.save(j, key: spec.key)
        let fd = open(part, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { throw BigError.sourceRead(String(cString: strerror(errno))) }
        defer { close(fd) }
        if j.size > 0 { ftruncate(fd, off_t(j.size)) }
        let segs = Int((j.size + j.segment - 1) / j.segment)
        let state = DownloadState(journal: j, key: spec.key, part: part, progress: progress)
        await state.report()
        try await withThrowingTaskGroup(of: Void.self) { g in
            var next = 0
            func add() async {
                while next < segs, await state.isDone(next) { next += 1 }
                guard next < segs else { return }
                let i = next; next += 1
                let (s, e) = range(i, j)
                g.addTask {
                    var busy = 0
                    // Within this run a broken stream continues from the bytes it already wrote (CRC carried on)
                    var at = s, crcState: UInt32 = 0xFFFF_FFFF
                    while true {
                        try Task.checkCancellation()
                        let req = try await drive.mediaRequest(spec.fileID, from: at, to: e)
                        let sink = SegmentSink(fd: fd, start: at, end: e, crcState: crcState) { n in Task { await state.add(n) } }
                        do {
                            try await sink.run(req)
                        } catch BigError.busy(let st, let m) {
                            busy += 1
                            at = sink.offset; crcState = sink.crcInv
                            if busy >= 6 { await state.add(-(at - s)); throw BigError.busy(st, m) }
                            try await Task.sleep(nanoseconds: UInt64(min(32, pow(2, Double(busy - 1))) * 1e9))
                            continue
                        } catch BigError.auth {
                            at = sink.offset; crcState = sink.crcInv
                            try await drive.refreshNow()
                            continue
                        } catch BigError.network(let m) {
                            busy += 1
                            at = sink.offset; crcState = sink.crcInv
                            if busy >= 4 { await state.add(-(at - s)); throw BigError.network(m) }
                            try await Task.sleep(nanoseconds: UInt64(Double(busy) * 0.5 * 1e9))
                            continue
                        } catch {
                            await state.add(-(sink.offset - s))
                            throw error
                        }
                        fsync(fd)
                        try await state.finish(i, crc: sink.crc)
                        return
                    }
                }
            }
            for _ in 0..<BigFiles.downloadStreams { await add() }
            while try await g.next() != nil { await add() }
        }
        j = await state.journal
        var m = MD5State(data: j.md5State) ?? MD5State()
        var p = j.prefix
        while p < segs { let (s, e) = range(p, j); try m.feed(path: part, from: s, count: e - s + 1); p += 1 }
        guard m.hex == j.md5 else {
            try? fm.removeItem(atPath: part); BigJournal.remove(spec.key)
            throw BigError.md5Mismatch(m.hex, j.md5)
        }
        fsync(fd)
        // Never overwrite something different that's already there: the old one keeps its place under a new name
        var dest = spec.dest
        if fm.fileExists(atPath: dest) {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
            let ext = (dest as NSString).pathExtension, base = (dest as NSString).deletingPathExtension
            let aside = base + " (old \(f.string(from: Date())))" + (ext.isEmpty ? "" : "." + ext)
            try? fm.moveItem(atPath: dest, toPath: aside)
            dest = spec.dest
        }
        guard rename(part, dest) == 0 else { throw BigError.sourceRead(String(cString: strerror(errno))) }
        if let mt = Format.parseModTime(j.modifiedTime) { try? fm.setAttributes([.modificationDate: mt], ofItemAtPath: dest) }
        let dfd = open((dest as NSString).deletingLastPathComponent, O_RDONLY)
        if dfd >= 0 { fsync(dfd); close(dfd) }
        BigJournal.remove(spec.key)
        return BigResult(fileID: spec.fileID, md5: m.hex, bytes: j.size, info: j.info)
    }

    static func range(_ i: Int, _ j: DownloadJournal) -> (Int64, Int64) {
        let s = Int64(i) * j.segment
        return (s, min(j.size, s + j.segment) - 1)
    }
    static func crcOf(_ path: String, _ offset: Int64, _ count: Int64) throws -> UInt32 {
        let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(offset))
        var left = count, crc: UInt32 = 0
        while left > 0 {
            guard let d = try h.read(upToCount: Int(min(left, 8 << 20))), !d.isEmpty else { throw BigError.sourceRead("short") }
            crc = CRC32C.checksum(d, seed: crc)
            left -= Int64(d.count)
        }
        return crc
    }
}

/// Download bookkeeping shared by the segment streams
private actor DownloadState {
    var journal: DownloadJournal
    let key: String
    let part: String
    let progress: @Sendable (Int64, Int64, ResumeInfo) -> Void
    private var bytes: Int64
    private var lastSave = Date()

    init(journal: DownloadJournal, key: String, part: String, progress: @escaping @Sendable (Int64, Int64, ResumeInfo) -> Void) {
        self.journal = journal; self.key = key; self.part = part; self.progress = progress
        bytes = journal.done.keys.reduce(Int64(0)) { let (s, e) = BigDownloader.range($1, journal); return $0 + e - s + 1 }
    }
    func isDone(_ i: Int) -> Bool { journal.done[i] != nil }
    func add(_ n: Int64) { bytes += n; report() }
    func report() { progress(max(0, bytes), journal.size, journal.info) }
    func finish(_ i: Int, crc: UInt32) throws {
        journal.done[i] = crc
        // Advance the in-order MD5 over finished segments
        var m = MD5State(data: journal.md5State) ?? MD5State()
        while journal.done[journal.prefix] != nil {
            let (s, e) = BigDownloader.range(journal.prefix, journal)
            try m.feed(path: part, from: s, count: e - s + 1)
            journal.prefix += 1
        }
        journal.md5State = m.data
        BigJournal.save(journal, key: key)
        report()
    }
}

// MARK: - Outage probe (TCP connect to Google, or the fake Drive in tests)

enum BigProbe {
    static func reachable(timeout: TimeInterval = 5) async -> Bool {
        let (host, port) = BigFiles.probeAddress
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let once = OnceFlag()
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready: if once.fire() { conn.cancel(); c.resume(returning: true) }
                case .failed, .cancelled: if once.fire() { conn.cancel(); c.resume(returning: false) }
                case .waiting: if once.fire() { conn.cancel(); c.resume(returning: false) }
                default: break
                }
            }
            conn.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if once.fire() { conn.cancel(); c.resume(returning: false) } }
        }
    }
}

final class OnceFlag: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func fire() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
