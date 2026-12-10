import Foundation
import AppKit
import UserNotifications

// MARK: - What the widget shows

enum Level: Int, Comparable {
    case ok = 0, warn = 1, bad = 2
    static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
}

struct Issue: Equatable {
    var key: String
    var level: Level
    var title: String      // shown next to the smiley
    var advice: String     // what to do (notification)
}

struct Snapshot {
    // Network
    var rx: Double = 0, tx: Double = 0
    var rxPeak: Double = 0
    var rxSession: Double = 0
    var rxHistory: [Double] = []
    var txHistory: [Double] = []
    var link = LinkInfo()
    var pingBox = Pinger.Stats()
    var pingNet = Pinger.Stats()
    var pingNetRecent = Pinger.Stats()
    var dns: Double?
    // CPU
    var cpu: Double?
    var cpuHistory: [Double] = []
    var cpuTemp: Double?
    var cpuTempPeak: Double?
    var thermal: Int = 0                // 0 nominal, 1 fair, 2 serious, 3 critical
    var topCPU: [ProcessUse] = []
    // GPU
    var gpu = GPUReading()
    var gpuHistory: [Double] = []
    var gpuTemp: Double?
    // Memory
    var memory = MemoryReading()
    var topMemory: [ProcessUse] = []
    var memHistory: [Double] = []
    // Disk
    var diskFree: Double?
    var diskTotal: Double?
    var diskRead: Double?
    var diskWrite: Double?
    var diskWriteHistory: [Double] = []
    var topWriters: [ProcessUse] = []
    var fullIn: Double?                 // seconds before the disk is full at the current pace
    // Fan
    var fanRPM: Double?
    var fanMax: Double?
    // Overall
    var issues: [Issue] = []
    var level: Level { issues.map(\.level).max() ?? .ok }
    var headline: String {
        guard let worst = issues.max(by: { $0.level < $1.level }) else { return "Tout va bien" }
        return worst.title
    }
}

// MARK: - Monitor

@MainActor
final class Monitor: ObservableObject {
    @Published var snap = Snapshot()

    private let queue = DispatchQueue(label: "822.stat.sampler", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let engine = Engine()
    private var lastNotified: [String: Date] = [:]
    private var lastLevels: [String: Level] = [:]

    init(snapshot: Snapshot? = nil) {
        if let snapshot { snap = snapshot }
    }

    func start() {
        let e = engine
        queue.async { e.prepare() }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 1.0)
        t.setEventHandler { [weak self] in
            let s = e.tick()
            Task { @MainActor [weak self] in self?.publish(s) }
        }
        t.resume()
        timer = t
    }

    private func publish(_ s: Snapshot) {
        snap = s
        notifyIfNeeded(s.issues)
    }

    // Urgent notifications: only for red problems, at most once every 15 minutes per problem.
    private func notifyIfNeeded(_ issues: [Issue]) {
        let enabled = UserDefaults.standard.object(forKey: "notifications") as? Bool ?? true
        var now: [String: Level] = [:]
        for i in issues { now[i.key] = i.level }
        defer { lastLevels = now }
        guard enabled else { return }
        for i in issues where i.level == .bad && lastLevels[i.key] != .bad {
            if let t = lastNotified[i.key], Date().timeIntervalSince(t) < 15 * 60 { continue }
            lastNotified[i.key] = Date()
            let c = UNMutableNotificationContent()
            c.title = "822.STAT — \(i.title)"
            c.body = i.advice
            c.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: i.key + UUID().uuidString, content: c, trigger: nil))
        }
    }
}

// MARK: - Sampling (runs on a background queue)

final class Engine: @unchecked Sendable {
    private let cpuSampler = CPUSampler()
    private let diskSampler = DiskSampler()
    private let gpuSampler = GPUSampler()
    private let processes = Processes()
    private let network = NetworkSampler()
    private let pingBox = Pinger()
    private let pingNet = Pinger()
    private var smc: SMC?
    private var tickCount = 0
    private var s = Snapshot()
    private var rxStart: UInt64?
    private var freeHistory: [(t: TimeInterval, free: Double)] = []
    private var dnsBusy = false
    private let lock = NSLock()

    func prepare() {
        smc = SMC()
        pingNet.setTarget("1.1.1.1")
        pingNet.start()
        pingBox.start()
        if let smc { Engine.writeSensorLog(smc) }
    }

    func tick() -> Snapshot {
        tickCount += 1
        let now = ProcessInfo.processInfo.systemUptime

        // Network, every second
        if let n = network.sample() {
            s.rx = n.rx; s.tx = n.tx
            if rxStart == nil { rxStart = n.totalRx }
            s.rxSession = Double(n.totalRx &- (rxStart ?? n.totalRx))
        }
        s.link = network.link
        pingBox.setTarget(s.link.router)
        s.rxHistory = Array((s.rxHistory + [s.rx]).suffix(120))
        s.txHistory = Array((s.txHistory + [s.tx]).suffix(120))
        s.rxPeak = s.rxHistory.max() ?? 0
        s.pingBox = pingBox.stats
        s.pingNet = pingNet.stats
        s.pingNetRecent = pingNet.stats(last: 60)
        if tickCount % 30 == 2 && !dnsBusy {
            dnsBusy = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let v = DNSCheck.measure()
                guard let self else { return }
                self.lock.lock(); self.s.dns = v ?? self.s.dns; self.dnsBusy = false; self.lock.unlock()
            }
        }

        // CPU, every second
        if let c = cpuSampler.sample() {
            s.cpu = c.total
            s.cpuHistory = Array((s.cpuHistory + [c.total]).suffix(120))
        }
        s.thermal = {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: return 0
            case .fair: return 1
            case .serious: return 2
            case .critical: return 3
            @unknown default: return 0
            }
        }()

        // Disk throughput, every second; free space every 5 seconds
        if let d = diskSampler.throughput() { s.diskRead = d.read; s.diskWrite = d.write }
        s.diskWriteHistory = Array((s.diskWriteHistory + [s.diskWrite ?? 0]).suffix(120))
        if tickCount % 5 == 1, let sp = DiskSampler.space() {
            s.diskFree = sp.free; s.diskTotal = sp.total
            freeHistory.append((now, sp.free))
            freeHistory = freeHistory.filter { now - $0.t <= 180 }
            if let first = freeHistory.first, now - first.t >= 60, first.free - sp.free > 50e6 {
                let rate = (first.free - sp.free) / (now - first.t)
                s.fullIn = sp.free / rate
            } else {
                s.fullIn = nil
            }
        }

        // Heavier readings every 2 seconds
        if tickCount % 2 == 0 {
            s.memory = MemorySampler.sample()
            s.memHistory = Array((s.memHistory + [s.memory.used]).suffix(60))
            let g = gpuSampler.sample()
            s.gpu = g
            s.gpuHistory = Array((s.gpuHistory + [g.utilization ?? 0]).suffix(60))
            if let smc {
                let r = smc.sample()
                s.cpuTemp = r.cpuTemp
                if let m = r.cpuTempMax { s.cpuTempPeak = max(s.cpuTempPeak ?? 0, m) }
                s.gpuTemp = r.gpuTemp
                s.fanRPM = r.fanRPM
                s.fanMax = r.fanMaxRPM
            }
            let procs = processes.sample()
            s.topCPU = Array(procs.filter { $0.cpu > 0.002 }.sorted { $0.cpu > $1.cpu }.prefix(3))
            s.topMemory = Array(procs.sorted { $0.memory > $1.memory }.prefix(3))
            s.topWriters = Array(procs.filter { $0.diskWrite > 100_000 }.sorted { $0.diskWrite > $1.diskWrite }.prefix(3))
        }

        lock.lock()
        s.issues = Engine.evaluate(s)
        let copy = s
        lock.unlock()
        return copy
    }

    /// The smiley's mood and the urgent alerts, with what to do about each problem.
    static func evaluate(_ s: Snapshot) -> [Issue] {
        var out: [Issue] = []
        switch s.thermal {
        case 2, 3:
            out.append(Issue(key: "thermal", level: .bad, title: "Surchauffe",
                             advice: "La puce ralentit pour refroidir. Ferme les apps lourdes (encodage, export) et laisse reposer quelques minutes."))
        case 1:
            out.append(Issue(key: "thermal", level: .warn, title: "Ça chauffe",
                             advice: "Le Mac commence à chauffer. Évite de lancer d'autres tâches lourdes en même temps."))
        default: break
        }
        if let t = s.cpuTemp {
            if t >= 98 {
                out.append(Issue(key: "temp", level: .bad, title: "Processeur brûlant",
                                 advice: "Plus de 98 °C : arrête les tâches lourdes et vérifie que l'arrière du Mac mini n'est pas obstrué."))
            } else if t >= 88 {
                out.append(Issue(key: "temp", level: .warn, title: "Processeur chaud", advice: "Température élevée."))
            }
        }
        if let free = s.diskFree {
            if free < 3e9 || (s.fullIn ?? .infinity) < 600 {
                out.append(Issue(key: "disk", level: .bad, title: "Disque plein",
                                 advice: "Il reste \(Fmt.bytes(free)). Un téléchargement ou un export va échouer : libère de la place ou déplace des fichiers."))
            } else if free < 10e9 {
                out.append(Issue(key: "disk", level: .warn, title: "Disque presque plein",
                                 advice: "Il reste \(Fmt.bytes(free))."))
            }
        }
        if s.memory.pressure >= 4 {
            out.append(Issue(key: "memory", level: .bad, title: "Mémoire saturée",
                             advice: "Le Mac se sert du disque comme mémoire et tout ralentit. Ferme des apps ou des onglets."))
        } else if s.memory.pressure == 2 {
            out.append(Issue(key: "memory", level: .warn, title: "Mémoire chargée", advice: "Pression mémoire élevée."))
        }
        let net = s.pingNetRecent
        if net.samples >= 10 {
            let box = s.pingBox
            if net.loss >= 0.5 {
                let where_ = (box.samples >= 10 && box.loss < 0.1) ? "La box répond : c'est la ligne internet qui est coupée." : "Le Mac ne joint plus la box : vérifie le câble ou le Wi-Fi."
                out.append(Issue(key: "net", level: .bad, title: "Connexion coupée", advice: where_))
            } else if net.loss >= 0.03 || (net.latency ?? 0) > 120 || (net.jitter ?? 0) > 40 {
                out.append(Issue(key: "net", level: .warn, title: "Connexion instable",
                                 advice: "Des pertes ou des à-coups sur la connexion."))
            }
        }
        if s.cpuHistory.count >= 60 {
            let avg = s.cpuHistory.suffix(60).reduce(0, +) / 60
            if avg > 0.9 { out.append(Issue(key: "cpu", level: .warn, title: "Processeur à fond", advice: "Utilisation au maximum depuis une minute.")) }
        }
        return out
    }

    /// Writes the list of sensors found, to understand a missing temperature.
    static func writeSensorLog(_ smc: SMC) {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/822.STAT", isDirectory: true)
        guard let dir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = (["822.STAT — capteurs trouvés \(Date())",
                     "SMC ouvert : \(smc.isOpen)",
                     "Capteurs CPU : \(smc.cpuKeys.count), GPU : \(smc.gpuKeys.count), ventilateurs : \(smc.fanCount)", ""]
                    + smc.inventory).joined(separator: "\n")
        try? text.write(to: dir.appendingPathComponent("capteurs.txt"), atomically: true, encoding: .utf8)
    }
}

// MARK: - Formatting

enum Fmt {
    private static func number(_ v: Double, decimals: Int) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.minimumFractionDigits = decimals
        f.maximumFractionDigits = decimals
        return f.string(from: NSNumber(value: v)) ?? "\(v)"
    }

    static func bytes(_ b: Double) -> String {
        if b >= 1e12 { return number(b / 1e12, decimals: 1) + " To" }
        if b >= 1e9 { return number(b / 1e9, decimals: b >= 1e10 ? 0 : 1) + " Go" }
        if b >= 1e6 { return number(b / 1e6, decimals: 0) + " Mo" }
        return number(b / 1e3, decimals: 0) + " Ko"
    }

    /// Memory sizes, counted like macOS does for memory (1 Go = 1 073 741 824 octets): 24 Go, not 26.
    static func memory(_ b: Double) -> String { bytes(b / 1.073741824) }

    /// Bytes per second as Mo/s or Ko/s.
    static func rate(_ b: Double) -> String {
        if b >= 1e9 { return number(b / 1e9, decimals: 2) + " Go/s" }
        if b >= 1e6 { return number(b / 1e6, decimals: b >= 1e8 ? 0 : 1) + " Mo/s" }
        return number(b / 1e3, decimals: 0) + " Ko/s"
    }

    /// Bytes per second as bits per second (how internet speeds are usually given).
    static func bits(_ b: Double) -> String {
        let bits = b * 8
        if bits >= 1e9 { return number(bits / 1e9, decimals: 2) + " Gb/s" }
        if bits >= 1e6 { return number(bits / 1e6, decimals: 0) + " Mb/s" }
        return number(bits / 1e3, decimals: 0) + " kb/s"
    }

    static func link(_ bps: Double) -> String {
        if bps >= 1e9 { return number(bps / 1e9, decimals: bps.truncatingRemainder(dividingBy: 1e9) == 0 ? 0 : 1) + " Gb/s" }
        return number(bps / 1e6, decimals: 0) + " Mb/s"
    }

    static func percent(_ v: Double) -> String { "\(Int((v * 100).rounded())) %" }

    static func temp(_ t: Double?) -> String { t.map { "\(Int($0.rounded())) °C" } ?? "—" }

    static func ms(_ v: Double?) -> String { v.map { $0 < 10 ? number($0, decimals: 0) + " ms" : "\(Int($0.rounded())) ms" } ?? "—" }

    static func duration(_ s: Double) -> String {
        if s < 90 { return "moins de 2 min" }
        let m = Int((s / 60).rounded())
        if m < 60 { return "environ \(m) min" }
        return "environ \(m / 60) h \(String(format: "%02d", m % 60))"
    }
}
