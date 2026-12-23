import Foundation
import Combine

/// "This Mac ↔ NAS": how fast the network between this Mac and the paired NAS is, both directions
/// (gigaferry-nas `/api/speedtest/lan`), over the route in use or any other one (NASRoutes). Several connections at
/// once, renewed until the time is up: one connection asking once for 1 GiB was over in under a second on a 10 Gbps
/// cable and measured mostly the start. Download: the NAS streams incompressible bytes and the Mac counts them.
/// Upload: the Mac posts random bytes, the NAS discards them. The result for the route in use also goes back to the NAS
/// (`/api/speedtest/lan/result`) so its dashboard knows this link's capacity.
@MainActor
final class LANSpeedTest {
    static let shared = LANSpeedTest()
    enum Phase: Equatable { case idle, download, upload, done, failed }

    private(set) var phase: Phase = .idle
    private(set) var downBps: Double = 0
    private(set) var upBps: Double = 0
    private(set) var error: String?
    private(set) var at: Date?
    /// The address being tested, or tested last
    private(set) var address: String?
    private let subject = PassthroughSubject<Void, Never>()
    var changes: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
    var running: Bool { phase == .download || phase == .upload }
    static let streams = 4

    private init() {
        if let d = Prefs.dictionary(forKey: "cf.nas.lanResult"), let down = d["down"] as? Double, let up = d["up"] as? Double {
            downBps = down; upBps = up; at = d["at"] as? Date; address = d["address"] as? String; phase = .done
        }
    }

    /// `seconds` per direction. `over`: another address of the same NAS (default: the one in use)
    func run(over: String? = nil, seconds: Double = 5, maxBytes: Int64 = 1 << 30, uploadChunk: Int = 16 << 20) async {
        let link = NASLink.shared
        guard !running, let active = link.apiClient, let pairing = link.pairing else { return }
        let target = over ?? pairing.address
        let client: NASClient
        if target == pairing.address { client = active }
        else if let u = URL(string: target) { client = NASClient(base: u, token: pairing.token) } else { return }
        error = nil
        address = target
        phase = .download; subject.send()
        do {
            guard let req = client.lanDownloadRequest(bytes: maxBytes) else { throw NASError.badAddress }
            let down = try await StreamCounter(request: req, streams: Self.streams, seconds: seconds).run()
            phase = .upload; subject.send()
            let up = try await Self.upload(client: client, seconds: seconds, chunk: uploadChunk)
            downBps = down; upBps = up
            let now = Date()
            at = now
            phase = .done
            Prefs.set(["down": down, "up": up, "at": now, "address": target] as [String: Any], forKey: "cf.nas.lanResult")
            NASRoutes.shared.noteResult(target, down: down, up: up)
            subject.send()
            let via = NASRoutes.shared.routes.first { $0.address == target }?.title ?? client.base.host ?? target
            link.engine?.addLog(.success, L("测速：这台 Mac ↔ NAS（\(via)）：下载 \(Format.speed(down))，上传 \(Format.speed(up))",
                                            "Speed test: this Mac ↔ NAS (\(via)): down \(Format.speed(down)), up \(Format.speed(up))"))
            guard target == link.pairing?.address else { return }
            FlowMonitor.shared.noteCapacity(NASSpeedResult(key: FlowMonitor.State.lanKey(deviceID: pairing.deviceID) ?? "lan:" + pairing.deviceName,
                                                           upBps: up, downBps: down, writeBps: nil, readBps: nil, at: now))
            try? await client.postLANResult(device: pairing.deviceName, downBps: down, upBps: up)
        } catch {
            self.error = error.localizedDescription
            phase = .failed
            subject.send()
        }
    }

    /// Random bytes over several connections until the time is up; speed = everything the NAS took / the time it took
    private static func upload(client: NASClient, seconds: Double, chunk: Int) async throws -> Double {
        let data = await Task.detached(priority: .userInitiated) { () -> Data in
            var d = Data(count: chunk)
            d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, chunk) }
            return d
        }.value
        _ = try await client.lanUpload(data.prefix(256 << 10))      // opens the first connection; errors show here
        let start = Date()
        let bytes = try await withThrowingTaskGroup(of: Int64.self) { g in
            for _ in 0..<streams {
                g.addTask {
                    var n: Int64 = 0
                    repeat { n += try await client.lanUpload(data).bytes } while Date().timeIntervalSince(start) < seconds
                    return n
                }
            }
            return try await g.reduce(0, +)
        }
        let secs = Date().timeIntervalSince(start)
        return secs > 0 ? Double(bytes) / secs : 0
    }

    /// Counts the bytes of several parallel downloads without keeping them; a download that ends early starts again
    private final class StreamCounter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let request: URLRequest, streams: Int, seconds: Double
        private let lock = NSLock()
        private var bytes: Int64 = 0
        private var first: Date?, last: Date?
        private var mark: (at: Date, bytes: Int64)?
        private var open = 0
        private var status = 0
        private var failure: Error?
        private var cont: CheckedContinuation<Double, Error>?
        private var session: URLSession!

        init(request: URLRequest, streams: Int, seconds: Double) {
            self.request = request; self.streams = streams; self.seconds = seconds
            super.init()
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 20
            cfg.urlCache = nil
            cfg.httpMaximumConnectionsPerHost = streams
            session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        }

        func run() async throws -> Double {
            defer { session.invalidateAndCancel() }
            return try await withCheckedThrowingContinuation { c in
                lock.lock(); cont = c; open = streams; lock.unlock()
                for _ in 0..<streams { session.dataTask(with: request).resume() }
            }
        }

        private func over(_ now: Date) -> Bool { first.map { now.timeIntervalSince($0) >= seconds } ?? false }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let good = code >= 200 && code < 300
            lock.lock(); if status == 0 || !good { status = code }; lock.unlock()
            completionHandler(good ? .allow : .cancel)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let now = Date()
            lock.lock()
            if first == nil { first = now }
            let done = over(now)
            if !done {
                bytes += Int64(data.count)
                last = now
                if mark == nil, now.timeIntervalSince(first!) >= min(1, seconds / 4) { mark = (now, bytes) }   // skip the ramp-up
            }
            lock.unlock()
            if done { dataTask.cancel() }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            if let e = error as? URLError, e.code != .cancelled { failure = e }
            if error == nil, status >= 200, status < 300, !over(Date()) {      // finished early (a fast link): again
                lock.unlock()
                session.dataTask(with: request).resume()
                return
            }
            open -= 1
            guard open == 0, let c = cont else { lock.unlock(); return }
            cont = nil
            let total = bytes, f = first, l = last, m = mark, st = status, why = failure
            lock.unlock()
            if st == 401 { c.resume(throwing: NASError.unauthorized); return }
            if st >= 400 { c.resume(throwing: NASError.server(code: "http_\(st)", message: "", status: st)); return }
            guard let f, let l, total > 0 else {
                c.resume(throwing: (why as? URLError).map { NASError.unreachable(NASClient.describe($0)) } ?? NASError.badResponse(st)); return
            }
            if let m, l.timeIntervalSince(m.at) > 0.3 { c.resume(returning: Double(total - m.bytes) / l.timeIntervalSince(m.at)) }
            else { c.resume(returning: Double(total) / max(0.001, l.timeIntervalSince(f))) }
        }
    }
}
