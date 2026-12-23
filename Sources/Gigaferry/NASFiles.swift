import AppKit
import Combine

// The NAS as a file location for this Mac (gigaferry-nas docs/FILES.md "Mac app"): paths, listings, and the two
// transfers the NAS can't do by itself — this Mac → NAS (the NAS's chunked, resumable upload API) and NAS → this Mac
// (HTTP Range downloads). Both are journaled in the data folder so they continue after a dropped connection, an app
// quit or a restart; network outages wait (and don't count as failures) until the NAS answers again.

// MARK: - CRC-32C (Castagnoli), slicing-by-8

enum CRC32C {
    nonisolated(unsafe) private static let tables: [[UInt32]] = {
        var t = [[UInt32]](repeating: [UInt32](repeating: 0, count: 256), count: 8)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0x82F63B78 : c >> 1 }
            t[0][i] = c
        }
        for i in 0..<256 { for k in 1..<8 { t[k][i] = (t[k - 1][i] >> 8) ^ t[0][Int(t[k - 1][i] & 0xff)] } }
        return t
    }()
    static func checksum(_ data: Data, seed: UInt32 = 0) -> UInt32 {
        var crc = ~seed
        let t = tables
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard var p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var n = raw.count
            t[0].withUnsafeBufferPointer { t0 in t[1].withUnsafeBufferPointer { t1 in t[2].withUnsafeBufferPointer { t2 in t[3].withUnsafeBufferPointer { t3 in
            t[4].withUnsafeBufferPointer { t4 in t[5].withUnsafeBufferPointer { t5 in t[6].withUnsafeBufferPointer { t6 in t[7].withUnsafeBufferPointer { t7 in
                while n >= 8 {
                    let lo = crc ^ (UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | UInt32(p[3]) << 24)
                    let hi = UInt32(p[4]) | UInt32(p[5]) << 8 | UInt32(p[6]) << 16 | UInt32(p[7]) << 24
                    crc = t7[Int(lo & 0xff)] ^ t6[Int((lo >> 8) & 0xff)] ^ t5[Int((lo >> 16) & 0xff)] ^ t4[Int(lo >> 24)]
                        ^ t3[Int(hi & 0xff)] ^ t2[Int((hi >> 8) & 0xff)] ^ t1[Int((hi >> 16) & 0xff)] ^ t0[Int(hi >> 24)]
                    p += 8; n -= 8
                }
                while n > 0 { crc = (crc >> 8) ^ t0[Int((crc ^ UInt32(p[0])) & 0xff)]; p += 1; n -= 1 }
            } } } } } } } }
        }
        return ~crc
    }
}

// MARK: - Paths and listings

/// Browse addresses the NAS with paths relative to its top: with one root (the usual /nas) that root's contents,
/// with several the roots by name.
@MainActor
enum NASPaths {
    nonisolated static let spec = "@nas"
    static var roots: [String] { NASLink.shared.status?.roots.filter { !$0.isEmpty } ?? [] }

    static func absolute(_ rel: String) -> String? { absolute(rel, roots: roots) }
    static func relative(_ abs: String) -> String { relative(abs, roots: roots) }
    nonisolated static func absolute(_ rel: String, roots: [String]) -> String? {
        let r = rel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if roots.count == 1 { return r.isEmpty ? roots[0] : join(roots[0], r) }
        guard let first = r.split(separator: "/").first.map(String.init),
              let root = roots.first(where: { ($0 as NSString).lastPathComponent == first }) else { return nil }
        let rest = r.split(separator: "/").dropFirst().joined(separator: "/")
        return rest.isEmpty ? root : join(root, rest)
    }
    nonisolated static func relative(_ abs: String, roots: [String]) -> String {
        guard let root = roots.filter({ abs == $0 || abs.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) else { return abs }
        let rest = String(abs.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if roots.count == 1 { return rest }
        let name = (root as NSString).lastPathComponent
        return rest.isEmpty ? name : name + "/" + rest
    }
    nonisolated static func join(_ a: String, _ b: String) -> String { a.hasSuffix("/") ? a + b : a + "/" + b }

    /// A Browse listing of the NAS (nil + reason when it fails)
    @MainActor static func list(_ rel: String) async -> (entries: [RemoteEntry]?, error: String?) {
        let link = NASLink.shared
        guard link.isPaired else { return (nil, NASError.notPaired.localizedDescription) }
        do {
            var roots = Self.roots
            if roots.isEmpty { roots = try await link.roots() }
            if roots.count > 1 && rel.isEmpty {
                return (roots.map { RemoteEntry(name: ($0 as NSString).lastPathComponent, path: ($0 as NSString).lastPathComponent, size: -1, isDir: true, modTime: nil) }, nil)
            }
            guard let abs = absolute(rel, roots: roots) else { return (nil, L("NAS 上没有这个文件夹。", "That folder isn't on the NAS.")) }
            let l = try await link.listLocal(abs)
            return (l.entries.map { e in
                RemoteEntry(name: e.name, path: rel.isEmpty ? e.name : rel + "/" + e.name, size: e.size, isDir: e.isDir, modTime: Format.parseModTime(e.modTime))
            }, nil)
        } catch { return (nil, error.localizedDescription) }
    }
}

// MARK: - Transfers between this Mac and the NAS

@MainActor
final class NASTransfers {
    static let shared = NASTransfers()

    enum Kind: String, Codable { case push, pull }
    enum State: String, Codable { case queued, running, waiting, done, failed, canceled }

    /// One file of a transfer, journaled so it can continue (push: the NAS's upload id; pull: the part file)
    struct FileItem: Codable, Equatable {
        var local: String            // push: source file; pull: destination file
        var remote: String           // push: name under the NAS folder ("Day 1/A001.mov"); pull: absolute NAS path
        var size: Int64
        var mtime: Date?
        var uploadID: String? = nil
        var done = false
    }
    struct Item: Codable, Equatable {
        var id: String
        var kind: Kind
        var title: String
        var fromLabel: String
        var toLabel: String
        var nasDir: String           // push: destination folder; pull: the folder the items came from
        var files: [FileItem]
        var state: State = .queued
        var doneBytes: Int64 = 0
        var move = false
        var then: [String: String]? = nil
        var error: String? = nil
        var note: String? = nil
        var startedAt: Date? = nil
        var finishedAt: Date? = nil
        var sources: [String] = []   // what Move removes afterwards (push: local items; pull: NAS paths)
        var conflict: String? = nil  // push: keepBoth (default) / replace (old one kept in _Gigaferry-replaced)
        var totalBytes: Int64 { files.reduce(0) { $0 + max(0, $1.size) } }
    }

    private(set) var items: [Item] = []
    private var speed: [String: Double] = [:]
    private var running: [String: Task<Void, Never>] = [:]
    private var lastSample: [String: (Date, Int64)] = [:]
    private let subject = PassthroughSubject<Void, Never>()
    private var pendingEmit = false
    var changes: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
    private var loaded = false
    /// Self-test: stop a push after this many chunks (simulates a crash mid-file)
    var testStopAfterChunks: Int?

    static var journalURL: URL { AppPaths.supportDir.appendingPathComponent("nas-transfers.json") }

    private init() {}

    // MARK: Journal

    func loadAndResume() {
        guard !loaded else { return }
        loaded = true
        if let d = try? Data(contentsOf: Self.journalURL) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            items = (try? dec.decode([Item].self, from: d)) ?? []
        }
        for i in items.indices where items[i].state == .running || items[i].state == .waiting || items[i].state == .queued {
            items[i].note = L("已在重新打开后继续", "Continued after reopening")
            start(items[i].id)
        }
        emit()
    }

    private func save() {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        guard let d = try? enc.encode(items.suffix(60)) else { return }
        let tmp = Self.journalURL.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: d, attributes: [.posixPermissions: 0o600])
        _ = rename(tmp.path, Self.journalURL.path)
    }

    private func emit() {
        guard !pendingEmit else { return }
        pendingEmit = true
        let t = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.pendingEmit = false; self?.subject.send() }
        }
        RunLoop.main.add(t, forMode: .default)
    }

    private func update(_ id: String, _ change: (inout Item) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
        emit()
    }
    private func item(_ id: String) -> Item? { items.first { $0.id == id } }

    // MARK: Starting

    /// This Mac → a NAS folder (`dir` absolute). Folders keep their structure; system junk is skipped.
    @discardableResult
    func push(_ urls: [URL], toDir dir: String, move: Bool = false, then: [String: String]? = nil) -> String {
        var files: [FileItem] = []
        let fm = FileManager.default
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let base = u.lastPathComponent
                let en = fm.enumerator(at: u, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey], options: [])
                while let f = en?.nextObject() as? URL {
                    let name = f.lastPathComponent
                    if name == ".DS_Store" || name.hasPrefix("._") || [".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems"].contains(name) {
                        if (try? f.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { en?.skipDescendants() }
                        continue
                    }
                    guard let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]), v.isRegularFile == true else { continue }
                    let rel = String(f.standardizedFileURL.path.dropFirst(u.standardizedFileURL.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    files.append(FileItem(local: f.path, remote: base + "/" + rel, size: Int64(v.fileSize ?? 0), mtime: v.contentModificationDate))
                }
            } else if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                files.append(FileItem(local: u.path, remote: u.lastPathComponent, size: Int64(v.fileSize ?? 0), mtime: v.contentModificationDate))
            }
        }
        let what = urls.count == 1 ? urls[0].lastPathComponent : L("\(urls.count) 项", "\(urls.count) items")
        let to = NASLink.shared.hostname + " · " + NASPaths.relative(dir)
        let it = Item(id: "local_" + UUID().uuidString.prefix(10).lowercased(), kind: .push, title: what + " → " + to,
                      fromLabel: urls.first?.deletingLastPathComponent().path ?? "", toLabel: to, nasDir: dir, files: files,
                      move: move, then: then, sources: urls.map(\.path))
        items.append(it)
        save(); emit()
        start(it.id)
        return it.id
    }

    /// Given files (with their path under `dir`) → a NAS folder; used by backup plans run on this Mac
    @discardableResult
    func pushFiles(_ files: [(URL, String)], toDir dir: String, title: String, conflict: String = "keepBoth") -> String {
        var list: [FileItem] = []
        for (u, rel) in files {
            guard let a = try? FileManager.default.attributesOfItem(atPath: u.path) else { continue }
            list.append(FileItem(local: u.path, remote: rel, size: (a[.size] as? NSNumber)?.int64Value ?? 0, mtime: a[.modificationDate] as? Date))
        }
        var it = Item(id: "local_" + UUID().uuidString.prefix(10).lowercased(), kind: .push,
                      title: L("\(title)（\(list.count) 个文件）", "\(title) (\(list.count) files)") + " → " + NASLink.shared.hostname,
                      fromLabel: files.first.map { ($0.0.path as NSString).deletingLastPathComponent } ?? "",
                      toLabel: NASLink.shared.hostname + " · " + NASPaths.relative(dir), nasDir: dir, files: list)
        it.conflict = conflict
        items.append(it)
        save(); emit()
        start(it.id)
        return it.id
    }

    /// Wait until a transfer has finished (done / failed / canceled)
    func wait(_ id: String) async -> (state: State, error: String?) {
        while true {
            guard let it = item(id) else { return (.canceled, nil) }
            if it.state == .done || it.state == .failed || it.state == .canceled { return (it.state, it.error) }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    /// NAS items → a folder on this Mac. Folders are listed on the NAS and come down file by file (each resumable).
    @discardableResult
    func pull(_ paths: [(abs: String, isDir: Bool, size: Int64)], into dest: URL, move: Bool = false) -> String {
        let what = paths.count == 1 ? (paths[0].abs as NSString).lastPathComponent : L("\(paths.count) 项", "\(paths.count) items")
        let from = paths.first.map { ($0.abs as NSString).deletingLastPathComponent } ?? ""
        let pending = paths.map { FileItem(local: dest.appendingPathComponent(($0.abs as NSString).lastPathComponent).path, remote: $0.abs,
                                           size: $0.isDir ? -1 : $0.size, mtime: nil) }
        let it = Item(id: "local_" + UUID().uuidString.prefix(10).lowercased(), kind: .pull, title: what + " → " + dest.lastPathComponent,
                      fromLabel: NASLink.shared.hostname + " · " + NASPaths.relative(from), toLabel: dest.path, nasDir: from,
                      files: pending, move: move, sources: paths.map(\.abs))
        items.append(it)
        save(); emit()
        start(it.id)
        return it.id
    }

    private func start(_ id: String) {
        guard running[id] == nil else { return }
        update(id) { $0.state = .running; if $0.startedAt == nil { $0.startedAt = Date() }; $0.error = nil }
        running[id] = Task { @MainActor [weak self] in
            await self?.run(id)
            self?.running[id] = nil
        }
    }

    func cancel(_ id: String) {
        running[id]?.cancel(); running[id] = nil
        if let it = item(id), it.kind == .push, let c = NASLink.shared.apiClient {
            for f in it.files where !f.done { if let u = f.uploadID { Task { await c.abortUpload(u) } } }
        }
        if let it = item(id), it.kind == .pull { for f in it.files where !f.done { try? FileManager.default.removeItem(atPath: Self.partPath(f.local)) } }
        update(id) { $0.state = .canceled; $0.finishedAt = Date() }
        save()
    }
    func retry(_ id: String) { update(id) { $0.state = .queued; $0.error = nil }; save(); start(id) }
    func remove(_ id: String) { if running[id] == nil { items.removeAll { $0.id == id }; save(); emit() } }

    // MARK: Running

    private func run(_ id: String) async {
        var attempt = 0
        while !Task.isCancelled {
            guard let it = item(id), let client = NASLink.shared.apiClient else {
                update(id) { $0.state = .failed; $0.error = NASError.notPaired.localizedDescription }; save(); return
            }
            do {
                if it.kind == .push { try await runPush(id, client) } else { try await runPull(id, client) }
                if Task.isCancelled { return }
                try await finishMove(id, client)
                update(id) { $0.state = .done; $0.finishedAt = Date() }
                save()
                return
            } catch is CancellationError {
                return
            } catch let e as NASError where Self.isNetwork(e) {
                // The NAS (or the network) is away: wait without giving up, probe again with back-off
                attempt += 1
                let wait = min(60.0, 2 * pow(2, Double(min(attempt, 5))))
                let at = item(id).map { Format.bytes($0.doneBytes) } ?? ""
                update(id) { $0.state = .waiting; $0.error = L("NAS 连不上，停在 \(at)，连上后从那里继续", "Can't reach the NAS — stopped at \(at); continues from there when it's back") }
                save()
                try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                update(id) { $0.state = .running }
            } catch {
                update(id) { $0.state = .failed; $0.error = error.localizedDescription; $0.finishedAt = Date() }
                save()
                return
            }
        }
    }

    static func isNetwork(_ e: NASError) -> Bool {
        if case .unreachable = e { return true }
        if case .server(_, _, let st) = e, st >= 500 || st == 0 || st == 429 { return true }
        return false
    }

    private func noteProgress(_ id: String, add bytes: Int64) {
        update(id) { $0.doneBytes += bytes }
        let now = Date()
        if let it = item(id) {
            if let (t, b) = lastSample[id], now.timeIntervalSince(t) >= 1 {
                let s = Double(it.doneBytes - b) / now.timeIntervalSince(t)
                speed[id] = (speed[id] ?? s) * 0.5 + s * 0.5
                lastSample[id] = (now, it.doneBytes)
            } else if lastSample[id] == nil { lastSample[id] = (now, it.doneBytes) }
        }
    }

    // Push: one file at a time, up to 4 chunks in parallel; the NAS's bitmap says what's still missing
    private func runPush(_ id: String, _ client: NASClient) async throws {
        guard var it = item(id) else { return }
        // Bytes already safe on the NAS count as done (resume)
        it.doneBytes = it.files.filter(\.done).reduce(0) { $0 + $1.size }
        update(id) { $0.doneBytes = it.doneBytes }
        let thenBody: [String: Any]? = it.then.map { t in t.reduce(into: [String: Any]()) { $0[$1.key] = $1.value } }
        for (fi, f) in it.files.enumerated() where !f.done {
            try Task.checkCancellation()
            // The source must still be the same file
            let attrs = try? FileManager.default.attributesOfItem(atPath: f.local)
            guard let size = (attrs?[.size] as? NSNumber)?.int64Value else {
                throw NASError.server(code: "source_gone", message: L("「\((f.local as NSString).lastPathComponent)」不见了（移动、删除，或者储存卡被拔掉了）。", "“\((f.local as NSString).lastPathComponent)” is gone (moved, deleted, or the card was unplugged)."), status: 0)
            }
            var uploadID = f.uploadID
            var missing: [Int]
            var chunkSize: Int
            if size != f.size { uploadID = nil }   // changed since: start over for this file
            if let u = uploadID, let st = try await client.uploadMissing(u) {
                missing = st.missing; chunkSize = st.chunkSize
                let have = Int64(max(0, st.chunks - st.missing.count)) * Int64(chunkSize)
                let resumed = min(have, size)
                if resumed > 0 {
                    noteProgress(id, add: resumed)
                    update(id) { $0.note = L("从 \(Format.bytes($0.doneBytes)) 继续，已到的部分不重传", "Continued from \(Format.bytes($0.doneBytes)) — nothing already sent was sent again") }
                }
            } else {
                let s = try await client.createUpload(dir: it.nasDir, name: f.remote, size: size, mtime: f.mtime, conflict: it.conflict ?? "keepBoth", then: thenBody)
                uploadID = s.id; chunkSize = s.chunkSize; missing = Array(0..<s.chunks)
                update(id) { $0.files[fi].uploadID = s.id; $0.files[fi].size = size }
                save()
            }
            guard let upID = uploadID else { continue }
            var sent = 0
            let path = f.local
            try await withThrowingTaskGroup(of: Int.self) { g in
                var next = 0
                func add() {
                    guard next < missing.count else { return }
                    let n = missing[next]; next += 1
                    let cs = chunkSize
                    g.addTask {
                        let data = try await Task.detached(priority: .userInitiated) { () -> Data in
                            let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                            defer { try? h.close() }
                            try h.seek(toOffset: UInt64(n) * UInt64(cs))
                            return try h.read(upToCount: cs) ?? Data()
                        }.value
                        try await client.putChunk(upID, n, data)
                        return data.count
                    }
                }
                for _ in 0..<4 { add() }
                while let bytes = try await g.next() {
                    noteProgress(id, add: Int64(bytes))
                    sent += 1
                    if let stop = testStopAfterChunks, sent >= stop { testStopAfterChunks = nil; g.cancelAll(); throw CancellationError() }
                    add()
                }
            }
            _ = try await client.completeUpload(upID)
            update(id) { $0.files[fi].done = true }
            save()
        }
    }

    // Pull: list folders on the NAS first, then each file with Range into a part file, 2 at a time
    private func runPull(_ id: String, _ client: NASClient) async throws {
        guard let it = item(id) else { return }
        // Expand folders (size -1) into their files
        if it.files.contains(where: { $0.size < 0 }) {
            var out: [FileItem] = []
            for f in it.files {
                if f.size >= 0 { out.append(f); continue }
                var queue = [(f.remote, f.local)]
                while let (dirAbs, dirLocal) = queue.first {
                    queue.removeFirst()
                    let l = try await client.browseLocal(dirAbs)
                    try FileManager.default.createDirectory(atPath: dirLocal, withIntermediateDirectories: true)
                    for e in l.entries {
                        let abs = e.path ?? NASPaths.join(dirAbs, e.name), loc = (dirLocal as NSString).appendingPathComponent(e.name)
                        if e.isDir { queue.append((abs, loc)) } else { out.append(FileItem(local: loc, remote: abs, size: e.size, mtime: Format.parseModTime(e.modTime))) }
                    }
                }
            }
            update(id) { $0.files = out }
            save()
        }
        guard let it2 = item(id) else { return }
        var done = it2.files.filter(\.done).reduce(Int64(0)) { $0 + $1.size }
        for f in it2.files where !f.done {
            let part = Self.partPath(f.local)
            done += (try? FileManager.default.attributesOfItem(atPath: part)[.size] as? NSNumber)?.int64Value ?? 0
        }
        update(id) { $0.doneBytes = done }
        let pending = it2.files.enumerated().filter { !$0.element.done }
        try await withThrowingTaskGroup(of: Void.self) { g in
            var next = 0
            func add() {
                guard next < pending.count else { return }
                let (fi, f) = pending[next]; next += 1
                g.addTask { @MainActor [weak self] in
                    guard let self else { return }
                    try await self.fetch(f, client: client) { n in self.noteProgress(id, add: n) }
                    self.update(id) { $0.files[fi].done = true }
                    self.save()
                }
            }
            add(); add()
            while try await g.next() != nil { add() }
        }
    }

    static func partPath(_ local: String) -> String {
        ((local as NSString).deletingLastPathComponent as NSString).appendingPathComponent("." + (local as NSString).lastPathComponent + ".gfpart")
    }

    /// One file: Range from what the part file already holds, size check, atomic rename, keep the NAS's time
    private func fetch(_ f: FileItem, client: NASClient, progress: @escaping @MainActor (Int64) -> Void) async throws {
        let part = Self.partPath(f.local)
        let fm = FileManager.default
        try fm.createDirectory(atPath: (f.local as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var have = (try? fm.attributesOfItem(atPath: part)[.size] as? NSNumber)?.int64Value ?? 0
        if f.size >= 0 && have > f.size { try? fm.removeItem(atPath: part); have = 0 }
        if !fm.fileExists(atPath: part) { fm.createFile(atPath: part, contents: nil) }
        if f.size < 0 || have < f.size {
            guard let req = client.fileRequest(f.remote, from: have) else { throw NASError.badAddress }
            let sink = RangeSink(path: part, offset: have, progress: progress)
            try await sink.run(req)
        }
        let got = (try? fm.attributesOfItem(atPath: part)[.size] as? NSNumber)?.int64Value ?? -1
        if f.size >= 0 && got != f.size {
            throw NASError.server(code: "size_mismatch", message: L("「\((f.local as NSString).lastPathComponent)」大小不对，会重新下载。", "“\((f.local as NSString).lastPathComponent)” arrived with the wrong size; it will be fetched again."), status: 0)
        }
        // Never overwrite something already there: keep both
        var dest = f.local
        if fm.fileExists(atPath: dest) { dest = Self.keepBothName(dest) }
        try fm.moveItem(atPath: part, toPath: dest)
        if let m = f.mtime { try? fm.setAttributes([.modificationDate: m], ofItemAtPath: dest) }
    }

    static func keepBothName(_ path: String) -> String {
        let ns = path as NSString, ext = ns.pathExtension, base = (ns.lastPathComponent as NSString).deletingPathExtension
        let dir = ns.deletingLastPathComponent
        var i = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)"
            let p = (dir as NSString).appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: p) { return p }
            i += 1
        }
    }

    /// Move (⌥): only after everything arrived; push → originals to this Mac's Trash, pull → NAS trash
    private func finishMove(_ id: String, _ client: NASClient) async throws {
        guard let it = item(id), it.move, it.files.allSatisfy(\.done) else { return }
        if it.kind == .push {
            let urls = it.sources.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            if isTestDataDir {   // self-tests never put anything in the real Trash
                let bin = AppPaths.supportDir.appendingPathComponent("test-trash", isDirectory: true)
                try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
                for u in urls { try? FileManager.default.moveItem(at: u, to: bin.appendingPathComponent(UUID().uuidString + "-" + u.lastPathComponent)) }
            } else if !urls.isEmpty { _ = try? await NSWorkspace.shared.recycle(urls) }
            update(id) { $0.note = L("原文件已移到这台 Mac 的废纸篓", "The originals are in this Mac's Trash") }
        } else {
            _ = try await client.localDelete(it.sources)
            update(id) { $0.note = L("原文件已移到 NAS 的 _Gigaferry-trash", "The originals are in the NAS's _Gigaferry-trash") }
        }
    }

    // MARK: Rows for the Transfers page ("On the NAS")

    var asJobs: [NASJob] {
        let iso = ISO8601DateFormatter()
        let raw: [[String: Any]] = items.map { it in
            var d: [String: Any] = ["id": it.id, "kind": it.kind.rawValue, "title": it.title, "attempts": 1, "origin": "mac-local",
                                    "state": it.state == .queued ? "queued" : it.state.rawValue,
                                    "src": ["type": "local", "path": it.kind == .push ? it.fromLabel : it.fromLabel],
                                    "dst": ["type": "local", "path": it.toLabel]]
            let files = it.files.count
            d["progress"] = ["bytes": it.doneBytes, "totalBytes": it.totalBytes, "files": it.files.filter(\.done).count, "totalFiles": files,
                             "speed": it.state == .running ? (speed[it.id] ?? 0) : 0,
                             "eta": (speed[it.id] ?? 0) > 0 ? Double(max(0, it.totalBytes - it.doneBytes)) / speed[it.id]! : NSNull(),
                             "listing": it.totalBytes == 0 && it.state == .running]
            if let s = it.startedAt { d["startedAt"] = iso.string(from: s) }
            if let f = it.finishedAt { d["finishedAt"] = iso.string(from: f) }
            if let e = it.error { d["error"] = ["code": it.state == .waiting ? "network" : "transfer", "message": e] }
            if let n = it.note { d["note"] = n }
            return d
        }
        guard let data = try? JSONSerialization.data(withJSONObject: raw) else { return [] }
        return (try? JSONDecoder().decode([NASJob].self, from: data)) ?? []
    }
    func note(_ id: String) -> String? { item(id)?.note }

    /// Running transfers as topology links: this Mac → NAS ("mac>nas") and NAS → this Mac ("nas>mac")
    var liveLinks: [FlowLink] {
        var push = 0.0, pull = 0.0, np = 0, nl = 0
        for it in items where it.state == .running {
            let s = speed[it.id] ?? 0
            if it.kind == .push { push += s; np += 1 } else { pull += s; nl += 1 }
        }
        var out: [FlowLink] = []
        if np > 0 { out.append(FlowLink(from: "mac", to: "nas", bps: push, jobs: np)) }
        if nl > 0 { out.append(FlowLink(from: "nas", to: "mac", bps: pull, jobs: nl)) }
        return out
    }
    var testItems: [Item] { items }
}

/// Writes a streamed HTTP body into a part file at an offset (Range resume), reporting bytes as they arrive
private final class RangeSink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let path: String
    private let offset: Int64
    private let progress: @MainActor (Int64) -> Void
    private var handle: FileHandle?
    private var cont: CheckedContinuation<Void, Error>?
    private var status = 0
    private var pendingProgress: Int64 = 0
    private var lastReport = Date()
    private let lock = NSLock()

    init(path: String, offset: Int64, progress: @escaping @MainActor (Int64) -> Void) {
        self.path = path; self.offset = offset; self.progress = progress
    }

    func run(_ req: URLRequest) async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.urlCache = nil
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.lock(); cont = c; lock.unlock()
                session.dataTask(with: req).resume()
            }
        } onCancel: { session.invalidateAndCancel() }
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let st = (response as? HTTPURLResponse)?.statusCode ?? 0
        lock.lock(); status = st; lock.unlock()
        // 200 = the whole file (the NAS ignored the range): start the part file over
        if st == 200 || st == 206, let h = FileHandle(forWritingAtPath: path) {
            if st == 200 { try? h.truncate(atOffset: 0) } else { try? h.seek(toOffset: UInt64(offset)) }
            if st == 200 { try? h.seek(toOffset: 0) }
            handle = h
            completionHandler(.allow)
        } else { completionHandler(.cancel) }
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        try? handle?.write(contentsOf: data)
        lock.lock()
        pendingProgress += Int64(data.count)
        let flush = Date().timeIntervalSince(lastReport) > 0.25
        let n = flush ? pendingProgress : 0
        if flush { pendingProgress = 0; lastReport = Date() }
        lock.unlock()
        if n > 0 { let p = progress; Task { @MainActor in p(n) } }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.synchronize(); try? handle?.close(); handle = nil
        lock.lock()
        let c = cont; cont = nil
        let st = status, rest = pendingProgress
        pendingProgress = 0
        lock.unlock()
        if rest > 0 { let p = progress; Task { @MainActor in p(rest) } }
        guard let c else { return }
        if st == 401 { c.resume(throwing: NASError.unauthorized); return }
        if st >= 400 || (st != 200 && st != 206 && st != 0) { c.resume(throwing: NASError.server(code: "http_\(st)", message: "", status: st)); return }
        if let e = error as? URLError { c.resume(throwing: e.code == .cancelled ? CancellationError() : NASError.unreachable(NASClient.describe(e))); return }
        if let error { c.resume(throwing: error); return }
        c.resume()
    }
}

/// Thumbnails for NAS images: small images come down once and are scaled here (cached by ThumbnailStore)
enum NASThumb {
    static func scaled(_ src: NSImage, px: CGFloat) -> NSImage? {
        guard let cg = src.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height), s = min(1, px / max(w, h))
        let tw = max(1, Int(w * s)), th = max(1, Int(h * s))
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return ctx.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: tw, height: th)) }
    }
}
