import Foundation
import Network
import CryptoKit

// Self-tests only (GIGAFERRY_SELFTEST_RESUME): an in-process stand-in for the parts of Google Drive v3 the big-file
// engine uses — token refresh, folders and lookups, resumable uploads (308 + Range, 256 KiB commit granularity),
// ranged downloads with md5Checksum — plus chaos knobs (random 503/429, connection resets mid-body, partial commits).
// Never talks to Google; listens on 127.0.0.1 only. Mirrors gigaferry-nas internal/gdrive/fakedrive.

final class FakeDriveServer: @unchecked Sendable {
    struct Chaos { var failRate = 0.0; var resetRate = 0.0; var partialRate = 0.0 }
    static let quantum = 256 << 10

    final class File { var id = "", name = "", mime = "", parents: [String] = [], data = Data(), md5 = "", modified = Date(), trashed = false }
    final class Session { var name = "", parent = "", size: Int64 = 0, modified = Date(), committed: Int64 = 0, buf = Data(), done: File? }

    private let lock = NSLock()
    private var files: [String: File] = [:]
    private var sessions: [String: Session] = [:]
    private var tokens: [String: Date] = [:]
    private var nextID = 0
    private var listener: NWListener?
    private var conns: [ObjectIdentifier: NWConnection] = [:]
    private let queue = DispatchQueue(label: "fakedrive", attributes: .concurrent)
    let refresh: String
    var chaos = Chaos()
    var tokenTTL: TimeInterval = 3600
    var latency: TimeInterval = 0   // added to every request (slows things down enough to interrupt them)
    private(set) var port: UInt16 = 0
    private var rnd = SystemRandomNumberGenerator()

    // Stats
    private(set) var bytesReceived: Int64 = 0
    private(set) var bytesServed: Int64 = 0
    private(set) var sessionsMade = 0
    private(set) var refreshes = 0

    init(refresh: String) {
        self.refresh = refresh
        let root = File(); root.id = "root"; root.name = "My Drive"; root.mime = "application/vnd.google-apps.folder"
        files["root"] = root
    }

    var base: String { "http://127.0.0.1:\(port)" }

    func start(port wanted: UInt16 = 0) throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: wanted) ?? .any)
        let l = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { st in if case .ready = st { ready.signal() } else if case .failed = st { ready.signal() } }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        guard let p = l.port?.rawValue else { throw NSError(domain: "fakedrive", code: 1) }
        port = p
        listener = l
    }
    /// Like the internet going away: the port stops answering, open transfers break
    func stop() {
        lock.lock(); let l = listener; listener = nil; let cs = Array(conns.values); conns.removeAll(); lock.unlock()
        l?.cancel()
        cs.forEach { $0.cancel() }
    }

    func issueToken(ttl: TimeInterval? = nil) -> String {
        lock.lock(); defer { lock.unlock() }
        nextID += 1
        let t = "ya29.fake-\(nextID)"
        tokens[t] = Date().addingTimeInterval(ttl ?? tokenTTL)
        return t
    }
    @discardableResult
    func seed(name: String, data: Data, parent: String = "root") -> String {
        lock.lock(); defer { lock.unlock() }
        nextID += 1
        let f = File(); f.id = String(format: "f%06d", nextID); f.name = name; f.mime = "application/octet-stream"; f.parents = [parent]
        f.data = data; f.md5 = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        files[f.id] = f
        return f.id
    }
    func sha256(name: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return files.values.filter { $0.name == name && !$0.trashed }.map { SHA256.hash(data: $0.data).map { String(format: "%02x", $0) }.joined() }
    }
    func liveFiles(named name: String) -> Int { lock.lock(); defer { lock.unlock() }; return files.values.filter { $0.name == name && !$0.trashed }.count }
    func makeFolder(_ name: String, parent: String = "root") -> String {
        lock.lock(); defer { lock.unlock() }
        nextID += 1
        let f = File(); f.id = String(format: "f%06d", nextID); f.name = name; f.mime = "application/vnd.google-apps.folder"; f.parents = [parent]
        files[f.id] = f
        return f.id
    }
    func delete(named name: String) { lock.lock(); files = files.filter { $0.value.name != name }; lock.unlock() }
    func expireSessions() { lock.lock(); sessions = sessions.filter { $0.value.done != nil }; lock.unlock() }
    func folderID(named name: String) -> String? { lock.lock(); defer { lock.unlock() }; return files.values.first { $0.name == name && $0.mime.hasSuffix("folder") }?.id }
    func stats() -> (received: Int64, served: Int64, sessions: Int, refreshes: Int) {
        lock.lock(); defer { lock.unlock() }; return (bytesReceived, bytesServed, sessionsMade, refreshes)
    }
    private func roll(_ p: Double) -> Bool { p > 0 && Double.random(in: 0..<1, using: &rnd) < p }

    // MARK: HTTP

    private struct Req { var method = "", path = "", query: [String: String] = [:], headers: [String: String] = [:], body = Data() }

    private func accept(_ c: NWConnection) {
        lock.lock(); conns[ObjectIdentifier(c)] = c; lock.unlock()
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c else { return }
            if case .cancelled = st { self.lock.lock(); self.conns[ObjectIdentifier(c)] = nil; self.lock.unlock() }
            if case .failed = st { c.cancel() }
        }
        c.start(queue: queue)
        readHead(c, Data())
    }

    private func readHead(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] d, _, done, err in
            guard let self else { return }
            var buf = acc
            if let d { buf.append(d) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                var req = Req()
                let lines = head.components(separatedBy: "\r\n")
                let first = lines.first?.split(separator: " ") ?? []
                guard first.count >= 2 else { c.cancel(); return }
                req.method = String(first[0])
                let target = String(first[1])
                if let q = target.firstIndex(of: "?") {
                    req.path = String(target[..<q])
                    for kv in target[target.index(after: q)...].split(separator: "&") {
                        let p = kv.split(separator: "=", maxSplits: 1).map { String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String($0) }
                        req.query[p[0]] = p.count > 1 ? p[1] : ""
                    }
                } else { req.path = target }
                for l in lines.dropFirst() {
                    guard let i = l.firstIndex(of: ":") else { continue }
                    req.headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
                }
                let rest = Data(buf[r.upperBound...])
                let len = Int(req.headers["content-length"] ?? "0") ?? 0
                if self.latency > 0 { self.queue.asyncAfter(deadline: .now() + self.latency) { self.route(c, req, already: rest, length: len) } }
                else { self.route(c, req, already: rest, length: len) }
                return
            }
            if done || err != nil || buf.count > 1 << 20 { c.cancel(); return }
            self.readHead(c, buf)
        }
    }

    /// Reads the body (or part of it, when a reset is rolled) then answers
    private func readBody(_ c: NWConnection, have: Data, length: Int, cutAt: Int?, _ then: @escaping (Data, Bool) -> Void) {
        if let cut = cutAt, have.count >= cut { then(have.prefix(cut), false); return }
        if have.count >= length { then(have.prefix(length), true); return }
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] d, _, done, err in
            var b = have
            if let d { b.append(d) }
            if (done || err != nil) && b.count < length { then(b, false); return }
            self?.readBody(c, have: b, length: length, cutAt: cutAt, then)
        }
    }

    private func send(_ c: NWConnection, _ status: Int, _ headers: [String: String] = [:], _ body: Data = Data(), cutBodyAt: Int? = nil) {
        let reason = [200: "OK", 206: "Partial Content", 308: "Resume Incomplete", 400: "Bad Request", 401: "Unauthorized",
                      404: "Not Found", 429: "Too Many Requests", 503: "Service Unavailable"][status] ?? "Status"
        var h = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (k, v) in headers { h += "\(k): \(v)\r\n" }
        h += "\r\n"
        var out = Data(h.utf8)
        out.append(cutBodyAt.map { body.prefix($0) } ?? body)
        c.send(content: out, completion: .contentProcessed { _ in
            if cutBodyAt != nil { c.cancel() } else { c.send(content: nil, isComplete: true, completion: .contentProcessed { _ in c.cancel() }) }
        })
    }
    private func json(_ c: NWConnection, _ status: Int, _ o: Any, headers: [String: String] = [:]) {
        var h = headers; h["Content-Type"] = "application/json"
        send(c, status, h, (try? JSONSerialization.data(withJSONObject: o)) ?? Data())
    }
    private func err(_ c: NWConnection, _ status: Int, _ reason: String, _ msg: String) {
        json(c, status, ["error": ["code": status, "message": msg, "errors": [["reason": reason, "message": msg]]]])
    }

    private func fileJSON(_ f: File) -> [String: Any] {
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var m: [String: Any] = ["id": f.id, "name": f.name, "mimeType": f.mime, "parents": f.parents, "trashed": f.trashed, "modifiedTime": iso.string(from: f.modified)]
        if !f.mime.hasSuffix("folder") { m["size"] = String(f.data.count); m["md5Checksum"] = f.md5 }
        return m
    }

    private func route(_ c: NWConnection, _ r: Req, already: Data, length: Int) {
        // Admin-free routes first
        if r.path == "/token" {
            readBody(c, have: already, length: length, cutAt: nil) { [self] body, _ in
                var form: [String: String] = [:]
                for kv in String(decoding: body, as: UTF8.self).split(separator: "&") {
                    let p = kv.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                    form[p[0]] = p.count > 1 ? p[1] : ""
                }
                guard form["grant_type"] == "refresh_token", form["refresh_token"] == refresh else { json(c, 400, ["error": "invalid_grant"]); return }
                lock.lock(); refreshes += 1; lock.unlock()
                json(c, 200, ["access_token": issueToken(), "expires_in": Int(tokenTTL), "token_type": "Bearer"])
            }
            return
        }
        let tok = (r.headers["authorization"] ?? "").replacingOccurrences(of: "Bearer ", with: "")
        lock.lock(); let okTok = tokens[tok].map { $0 > Date() } ?? false; lock.unlock()
        guard okTok else { readBody(c, have: already, length: length, cutAt: nil) { [self] _, _ in err(c, 401, "authError", "Invalid Credentials") }; return }
        if roll(chaos.failRate) {
            readBody(c, have: already, length: length, cutAt: nil) { [self] _, _ in
                if Bool.random() { err(c, 429, "rateLimitExceeded", "Rate Limit Exceeded") } else { err(c, 503, "backendError", "Backend Error") }
            }
            return
        }
        switch (r.method, r.path) {
        case ("POST", "/upload/drive/v3/files"): readBody(c, have: already, length: length, cutAt: nil) { [self] b, _ in startUpload(c, r, b) }
        case ("PUT", "/upload/drive/v3/files"): putChunk(c, r, already: already, length: length)
        case ("GET", "/drive/v3/files"): list(c, r)
        case ("POST", "/drive/v3/files"):
            readBody(c, have: already, length: length, cutAt: nil) { [self] b, _ in
                let m = (try? JSONSerialization.jsonObject(with: b)) as? [String: Any] ?? [:]
                lock.lock(); nextID += 1
                let f = File(); f.id = String(format: "f%06d", nextID); f.name = m["name"] as? String ?? ""; f.mime = "application/vnd.google-apps.folder"
                f.parents = m["parents"] as? [String] ?? []; files[f.id] = f; let out = fileJSON(f); lock.unlock()
                json(c, 200, out)
            }
        default:
            if r.path.hasPrefix("/drive/v3/files/") {
                let id = String(r.path.dropFirst("/drive/v3/files/".count))
                if r.method == "PATCH" {
                    readBody(c, have: already, length: length, cutAt: nil) { [self] b, _ in patch(c, r, id, b) }
                } else if r.query["alt"] == "media" { media(c, r, id) }
                else {
                    lock.lock(); let f = files[id].map(fileJSON); lock.unlock()
                    if let f { json(c, 200, f) } else { err(c, 404, "notFound", "File not found: " + id) }
                }
            } else { err(c, 404, "notFound", "not found") }
        }
    }

    private func list(_ c: NWConnection, _ r: Req) {
        let q = r.query["q"] ?? ""
        func grab(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern), let m = re.firstMatch(in: q, range: NSRange(q.startIndex..., in: q)),
                  let rr = Range(m.range(at: 1), in: q) else { return nil }
            return String(q[rr]).replacingOccurrences(of: "\\'", with: "'").replacingOccurrences(of: "\\\\", with: "\\")
        }
        let parent = grab("'((?:[^'\\\\]|\\\\.)*)' in parents"), name = grab("name = '((?:[^'\\\\]|\\\\.)*)'")
        lock.lock()
        let out = files.values.filter { f in !f.trashed && f.id != "root" && (name == nil || f.name == name) && (parent == nil || f.parents.contains(parent!)) }
            .sorted { $0.id < $1.id }.map(fileJSON)
        lock.unlock()
        json(c, 200, ["files": out])
    }

    private func patch(_ c: NWConnection, _ r: Req, _ id: String, _ b: Data) {
        let m = (try? JSONSerialization.jsonObject(with: b)) as? [String: Any] ?? [:]
        lock.lock()
        guard let f = files[id] else { lock.unlock(); err(c, 404, "notFound", "File not found"); return }
        if let n = m["name"] as? String { f.name = n }
        if let t = m["trashed"] as? Bool { f.trashed = t }
        if let rm = r.query["removeParents"] { f.parents.removeAll { $0 == rm } }
        if let add = r.query["addParents"] { f.parents.append(add) }
        let out = fileJSON(f)
        lock.unlock()
        json(c, 200, out)
    }

    private func media(_ c: NWConnection, _ r: Req, _ id: String) {
        lock.lock(); let data = files[id]?.data; lock.unlock()
        guard let data else { err(c, 404, "notFound", "File not found"); return }
        var start = 0, end = data.count - 1, status = 200
        var headers: [String: String] = [:]
        if let rg = r.headers["range"], rg.hasPrefix("bytes=") {
            let parts = rg.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            start = Int(parts[0]) ?? 0
            if parts.count > 1, let e = Int(parts[1]) { end = min(e, data.count - 1) }
            status = 206
            headers["Content-Range"] = "bytes \(start)-\(end)/\(data.count)"
        }
        let body = data.subdata(in: start..<(end + 1))
        let cut: Int? = roll(chaos.resetRate) ? Int.random(in: 0...body.count) : nil
        lock.lock(); bytesServed += Int64(cut ?? body.count); lock.unlock()
        send(c, status, headers, body, cutBodyAt: cut)
    }

    private func startUpload(_ c: NWConnection, _ r: Req, _ b: Data) {
        let m = (try? JSONSerialization.jsonObject(with: b)) as? [String: Any] ?? [:]
        guard let size = Int64(r.headers["x-upload-content-length"] ?? ""), let parents = m["parents"] as? [String], let p = parents.first else {
            err(c, 400, "badRequest", "missing size or parent"); return
        }
        lock.lock()
        nextID += 1
        let sid = String(format: "s%06d", nextID)
        let s = Session(); s.name = m["name"] as? String ?? ""; s.parent = p; s.size = size
        if let mt = m["modifiedTime"] as? String, let d = Format.parseModTime(mt) { s.modified = d }
        sessions[sid] = s; sessionsMade += 1
        lock.unlock()
        send(c, 200, ["Location": base + "/upload/drive/v3/files?uploadType=resumable&upload_id=" + sid])
    }

    private func answer(_ c: NWConnection, _ s: Session) {
        lock.lock()
        if let f = s.done { let out = fileJSON(f); lock.unlock(); json(c, 200, out); return }
        let committed = s.committed
        lock.unlock()
        send(c, 308, committed > 0 ? ["Range": "bytes=0-\(committed - 1)"] : [:])
    }

    private func putChunk(_ c: NWConnection, _ r: Req, already: Data, length: Int) {
        let sid = r.query["upload_id"] ?? ""
        lock.lock(); let s = sessions[sid]; lock.unlock()
        guard let s else { readBody(c, have: already, length: length, cutAt: nil) { [self] _, _ in err(c, 404, "notFound", "Upload session not found") }; return }
        let cr = r.headers["content-range"] ?? ""
        if cr.hasPrefix("bytes */") { readBody(c, have: already, length: length, cutAt: nil) { [self] _, _ in answer(c, s) }; return }
        let nums = cr.replacingOccurrences(of: "bytes ", with: "").split(whereSeparator: { $0 == "-" || $0 == "/" }).compactMap { Int64($0) }
        guard nums.count == 3, nums[2] == s.size else { readBody(c, have: already, length: length, cutAt: nil) { [self] _, _ in err(c, 400, "badContentRange", "bad Content-Range") }; return }
        let start = nums[0], end = nums[1], total = nums[2]
        lock.lock(); let committed = s.committed; lock.unlock()
        let last = end + 1 == total
        guard start <= committed else { readBody(c, have: already, length: length, cutAt: nil) { [self] _, _ in err(c, 400, "badContentRange", "chunk doesn't start at the committed offset") }; return }
        guard last || (end - start + 1) % Int64(Self.quantum) == 0 else { readBody(c, have: already, length: length, cutAt: nil) { [self] _, _ in err(c, 400, "badChunk", "chunk size must be a multiple of 256 KiB") }; return }
        let want = Int(end - start + 1)
        let reset = roll(chaos.resetRate)
        let cut: Int? = reset ? Int.random(in: 0...want) : nil
        readBody(c, have: already, length: length, cutAt: cut) { [self] body, complete in
            lock.lock()
            bytesReceived += Int64(body.count)
            var usable = body.count
            if usable < want || roll(chaos.partialRate) {
                if usable == want && want > Self.quantum { usable = want / 2 }
                if !(last && usable == want) { usable = usable / Self.quantum * Self.quantum }
            }
            let skip = Int(s.committed - start)
            if usable > skip {
                s.buf = s.buf.prefix(Int(s.committed)) + body.subdata(in: skip..<usable)
                s.committed = start + Int64(usable)
            }
            if s.committed == s.size && s.done == nil {
                nextID += 1
                let f = File(); f.id = String(format: "f%06d", nextID); f.name = s.name; f.mime = "application/octet-stream"; f.parents = [s.parent]
                f.data = s.buf; f.md5 = Insecure.MD5.hash(data: s.buf).map { String(format: "%02x", $0) }.joined(); f.modified = s.modified
                files[f.id] = f; s.done = f; s.buf = Data()
            }
            lock.unlock()
            if reset || !complete { c.cancel(); return }
            answer(c, s)
        }
    }
}
