import Foundation
import Darwin

/// Sends one ping per second to a target (the box, or 1.1.1.1 for internet) and keeps
/// the last 5 minutes of results: round-trip time, variation (jitter) and losses.
/// Uses the unprivileged ICMP socket macOS offers, so no administrator rights are needed.
final class Pinger: @unchecked Sendable {
    private let lock = NSLock()
    private var target: String?
    private var results: [Double?] = []      // nil = lost
    private var running = false
    private let id = UInt16.random(in: 1...0xfffe)
    private var seq: UInt16 = 0

    struct Stats {
        var latency: Double?    // ms, median of the last 10 answers
        var jitter: Double?     // ms
        var loss: Double = 0    // 0...1 over the window
        var samples = 0
    }

    func setTarget(_ t: String?) {
        lock.lock()
        if t != target { target = t; results.removeAll() }
        lock.unlock()
    }

    func start() {
        guard !running else { return }
        running = true
        let t = Thread { [weak self] in self?.loop() }
        t.qualityOfService = .utility
        t.start()
    }

    var stats: Stats { stats(last: 300) }

    /// Results over the last `n` seconds.
    func stats(last n: Int) -> Stats {
        lock.lock(); let window = Array(results.suffix(n)); lock.unlock()
        var s = Stats()
        s.samples = window.count
        guard !window.isEmpty else { return s }
        let lost = window.filter { $0 == nil }.count
        s.loss = Double(lost) / Double(window.count)
        let answers = window.compactMap { $0 }
        let recent = Array(answers.suffix(10)).sorted()
        if !recent.isEmpty { s.latency = recent[recent.count / 2] }
        let last = Array(answers.suffix(30))
        if last.count > 2 {
            var d = 0.0
            for i in 1..<last.count { d += abs(last[i] - last[i - 1]) }
            s.jitter = d / Double(last.count - 1)
        }
        return s
    }

    private func record(_ v: Double?) {
        lock.lock()
        results.append(v)
        if results.count > 300 { results.removeFirst(results.count - 300) }
        lock.unlock()
    }

    private func loop() {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { running = false; return }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        while true {
            lock.lock(); let host = target; lock.unlock()
            let started = Date()
            if let host, var addr = Pinger.address(host) {
                seq &+= 1
                let mySeq = seq
                var packet = Pinger.echo(id: id, seq: mySeq)
                let sent = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, &packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                var answered: Double?
                if sent > 0 {
                    var buf = [UInt8](repeating: 0, count: 1500)
                    while Date().timeIntervalSince(started) < 1.0 {
                        let n = recv(fd, &buf, buf.count, 0)
                        if n <= 0 { break }
                        var off = 0
                        if buf[0] >> 4 == 4 { off = Int(buf[0] & 0x0f) * 4 }   // skip the IP header if present
                        guard n >= off + 8, buf[off] == 0 else { continue }      // type 0 = echo reply
                        let rseq = UInt16(buf[off + 6]) << 8 | UInt16(buf[off + 7])
                        if rseq == mySeq {
                            answered = Date().timeIntervalSince(started) * 1000
                            break
                        }
                    }
                }
                record(answered)
            }
            let spent = Date().timeIntervalSince(started)
            if spent < 1 { Thread.sleep(forTimeInterval: 1 - spent) }
        }
    }

    private static func address(_ host: String) -> sockaddr_in? {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { return nil }
        return a
    }

    private static func echo(id: UInt16, seq: UInt16) -> [UInt8] {
        var p: [UInt8] = [8, 0, 0, 0, UInt8(id >> 8), UInt8(id & 0xff), UInt8(seq >> 8), UInt8(seq & 0xff)]
        p += Array("822.STAT ping".utf8)
        var sum: UInt32 = 0
        var i = 0
        while i < p.count {
            let hi = UInt32(p[i]) << 8
            let lo = i + 1 < p.count ? UInt32(p[i + 1]) : 0
            sum += hi | lo
            i += 2
        }
        while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
        let c = ~UInt16(sum & 0xffff)
        p[2] = UInt8(c >> 8); p[3] = UInt8(c & 0xff)
        return p
    }
}

/// Time to resolve a name the DNS has never seen (so nothing comes from a cache).
enum DNSCheck {
    static func measure() -> Double? {
        let host = "x\(UInt32.random(in: 100000...999999)).example.com"
        var res: UnsafeMutablePointer<addrinfo>?
        let t0 = Date()
        let r = getaddrinfo(host, nil, nil, &res)
        let ms = Date().timeIntervalSince(t0) * 1000
        if res != nil { freeaddrinfo(res) }
        // NXDOMAIN (no such name) is the expected answer: it still measures the round trip.
        return (r == 0 || r == EAI_NONAME) && ms < 5000 ? ms : nil
    }
}
