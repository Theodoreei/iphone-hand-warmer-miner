import CryptoKit
import Foundation

/// Shared counters the mining threads write and the UI reads.
nonisolated final class MinerStats: @unchecked Sendable {
    private let lock = NSLock()
    private var hashrates: [Int: Double] = [:]
    private(set) var accepted = 0
    private(set) var rejected = 0
    private(set) var blocks = 0
    private(set) var status = ""

    func snapshot() -> (hashrate: Double, accepted: Int, rejected: Int, blocks: Int, status: String) {
        lock.withLock { (hashrates.values.reduce(0, +), accepted, rejected, blocks, status) }
    }
    func reset() {
        lock.withLock { hashrates = [:]; accepted = 0; rejected = 0; blocks = 0; status = "" }
    }
    func setHashrate(_ rate: Double, thread: Int) { lock.withLock { hashrates[thread] = rate } }
    func setStatus(_ text: String) { lock.withLock { status = text } }
    func record(_ feedback: String) {
        lock.withLock {
            let parts = feedback.split(separator: ",", omittingEmptySubsequences: false)
            switch parts.first {
            case "GOOD": accepted += 1; status = "Mining"
            case "BLOCK": accepted += 1; blocks += 1; status = "Found a block!"
            case "BAD":
                rejected += 1
                status = parts.count > 1 ? "Rejected: \(parts[1])" : "Share rejected"
            default: break
            }
        }
    }
}

struct MinerConfig: Sendable {
    var username: String
    var miningKey: String  // empty = no key
    var rigName = "iPhone"
    var minerID = Int.random(in: 0...2811)  // groups this run's threads together in the wallet
}

/// Mines Duino-Coin (DUCO-S1: SHA-1 nonce search) with one pool connection per thread,
/// following the protocol of the official PC miner.
nonisolated enum DuinoMiner {
    static let software = "Hand Warmer Miner 1.0"

    static func run(thread: Int, config: MinerConfig, stats: MinerStats) {
        var failures = 0
        while !Thread.current.isCancelled {
            let (host, port) = fetchPool() ?? ("server.duinocoin.com", 2813)
            guard let socket = LineSocket(host: host, port: port), socket.readLine() != nil else {
                failures += 1
                stats.setStatus("Can't reach the pool, retrying…")
                sleep(seconds: min(60, Double(failures) * 5))
                continue
            }
            failures = 0
            mine(on: socket, thread: thread, config: config, stats: stats)
            stats.setHashrate(0, thread: thread)
            sleep(seconds: 3)
        }
        stats.setHashrate(0, thread: thread)
    }

    /// Mines on one connection until it fails or the thread is cancelled.
    private static func mine(on socket: LineSocket, thread: Int, config: MinerConfig, stats: MinerStats) {
        let key = config.miningKey.isEmpty ? "None" : config.miningKey
        while !Thread.current.isCancelled {
            guard socket.send("JOB,\(config.username),LOW,\(key),"),
                  let line = socket.readLine() else { return }
            let job = line.split(separator: ",").map(String.init)
            guard job.count == 3, let diff = Int(job[2]) else {
                stats.setStatus("Pool: \(job.count > 1 ? job[1] : line)")
                sleep(seconds: 3)
                continue
            }
            guard let (nonce, rate) = solve(prefix: job[0], targetHex: job[1], difficulty: diff) else {
                if Thread.current.isCancelled { return }
                continue  // no answer in range: ask for a new job
            }
            stats.setHashrate(rate, thread: thread)
            let result = "\(nonce),\(rate),\(software),\(config.rigName),,\(config.minerID)"
            guard socket.send(result), let feedback = socket.readLine() else { return }
            stats.record(feedback)
        }
    }

    /// Finds the nonce in 0...100*difficulty where SHA1(prefix + "\(nonce)") == target.
    static func solve(prefix: String, targetHex: String, difficulty: Int) -> (nonce: Int, hashrate: Double)? {
        guard let target = bytes(fromHex: targetHex), target.count == Insecure.SHA1.byteCount else { return nil }
        var base = Insecure.SHA1()
        base.update(data: Data(prefix.utf8))
        var digits = [UInt8](repeating: 0, count: 20)
        let start = DispatchTime.now().uptimeNanoseconds
        let limit = 100 * difficulty

        return digits.withUnsafeMutableBufferPointer { buf -> (Int, Double)? in
            for nonce in 0...limit {
                if nonce & 0xFFFF == 0, Thread.current.isCancelled { return nil }
                // Write the nonce's decimal digits into the end of the buffer.
                var n = nonce, i = buf.count
                repeat { i -= 1; buf[i] = UInt8(48 + n % 10); n /= 10 } while n > 0
                var h = base
                h.update(bufferPointer: UnsafeRawBufferPointer(UnsafeBufferPointer(rebasing: buf[i...])))
                if h.finalize().elementsEqual(target) {
                    let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
                    return (nonce, seconds > 0 ? Double(nonce) / seconds : 0)
                }
            }
            return nil
        }
    }

    private static func fetchPool() -> (String, Int)? {
        guard let url = URL(string: "https://server.duinocoin.com/getPool"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["success"] as? Bool == true,
              let ip = json["ip"] as? String, let port = json["port"] as? Int
        else { return nil }
        return (ip, port)
    }

    private static func bytes(fromHex hex: String) -> [UInt8]? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let b = UInt8(String(decoding: chars[i...i + 1], as: UTF8.self), radix: 16) else { return nil }
            out.append(b)
        }
        return out
    }

    /// Sleeps in short steps so a cancelled thread exits quickly.
    private static func sleep(seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !Thread.current.isCancelled { Thread.sleep(forTimeInterval: 0.25) }
    }
}

/// A tiny blocking TCP socket that sends text and reads newline-terminated lines.
nonisolated final class LineSocket {
    private let fd: Int32
    private var pending: [UInt8] = []

    init?(host: String, port: Int, timeout: Int = 10) {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0 else { return nil }
        defer { freeaddrinfo(list) }

        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        var on: Int32 = 1
        var connected: Int32 = -1
        var ai = list
        while let info = ai?.pointee, connected < 0 {
            let s = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            if s >= 0 {
                setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                if connect(s, info.ai_addr, info.ai_addrlen) == 0 { connected = s } else { close(s) }
            }
            ai = info.ai_next
        }
        guard connected >= 0 else { return nil }
        fd = connected
    }

    deinit { close(fd) }

    func send(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }

    func readLine() -> String? {
        var chunk = [UInt8](repeating: 0, count: 512)
        while true {
            if let nl = pending.firstIndex(of: 10) {
                let line = String(decoding: pending[..<nl], as: UTF8.self)
                pending.removeSubrange(...nl)
                return line.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { return nil }
            pending += chunk[..<n]
        }
    }
}
