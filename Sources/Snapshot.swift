import SwiftUI
import AppKit

/// Renders the widget in every state to PNG files, with example values and then with the
/// real measures of the build machine. Used by the build to check the interface before publishing.
private func captureWindow(_ number: Int) -> CGImage? {
    typealias Fn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    guard let lib = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
          let sym = dlsym(lib, "CGWindowListCreateImage") else { return nil }
    let fn = unsafeBitCast(sym, to: Fn.self)
    return fn(CGRect.null, 8, UInt32(number), 9)?.takeRetainedValue()
}

private func writePNG(_ cg: CGImage, _ url: URL) {
    let rep = NSBitmapImageRep(cgImage: cg)
    if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: url) }
}

@MainActor
enum Snapshots {
    enum Scenario { case ok, warm, diskFull, offline }

    static func example(_ kind: Scenario) -> Snapshot {
        var s = Snapshot()
        s.rx = 18_400_000; s.tx = 1_150_000; s.rxSession = 14.2e9
        s.rxHistory = (0..<120).map { i in i < 45 ? 1.5e6 + Double(i % 5) * 3e5 : 1.55e7 + Double((i * 7) % 11) * 5e5 }
        s.txHistory = (0..<120).map { i in 5e5 + Double((i * 3) % 7) * 1e5 }
        s.rxPeak = s.rxHistory.max() ?? 0
        s.link = LinkInfo(interface: "en0", kind: "Ethernet", speed: 2.5e9, router: "192.168.1.1")
        s.pingBox = Pinger.Stats(latency: 0.6, jitter: 0.2, loss: 0, samples: 300)
        s.pingNet = Pinger.Stats(latency: 9, jitter: 1.8, loss: 0, samples: 300)
        s.pingNetRecent = s.pingNet
        s.dns = 12
        s.cpu = 0.23
        s.cpuHistory = (0..<120).map { i in 0.18 + Double((i * 5) % 9) * 0.012 }
        s.cpuTemp = 46; s.cpuTempPeak = 68; s.thermal = 0
        s.topCPU = [ProcessUse(name: "822.YT", cpu: 0.11), ProcessUse(name: "Safari", cpu: 0.04)]
        s.gpu = GPUReading(utilization: 0.07, memory: 1.3e9,
                           apps: [(name: "Affichage des écrans", share: 0.05), (name: "Safari", share: 0.01)])
        s.gpuHistory = (0..<60).map { i in 0.05 + Double((i * 3) % 5) * 0.01 }
        s.gpuTemp = 41
        let gib = 1.073741824e9
        s.memory = MemoryReading(used: 9.6 * gib, total: 24 * gib, appMemory: 6.9 * gib, wired: 1.9 * gib,
                                 compressed: 0.8 * gib, swap: 0, pressure: 1)
        s.memHistory = (0..<60).map { i in (9.1 + Double((i * 7) % 5) * 0.12) * gib }
        s.topMemory = [ProcessUse(name: "Premiere Pro", memory: 3.1 * gib), ProcessUse(name: "Safari", memory: 1.2 * gib)]
        s.diskFree = 182e9; s.diskTotal = 494e9; s.diskRead = 2.1e6; s.diskWrite = 4.3e6
        s.topWriters = [ProcessUse(name: "822.YT", diskWrite: 3.9e6)]
        s.diskWriteHistory = (0..<120).map { i in 2e6 + Double((i * 5) % 7) * 6e5 }
        s.fanRPM = 1180; s.fanMax = 4900

        switch kind {
        case .ok: break
        case .warm:
            s.cpu = 0.94
            s.cpuHistory = (0..<120).map { i in i < 40 ? 0.3 : 0.9 + Double(i % 4) * 0.02 }
            s.cpuTemp = 91; s.cpuTempPeak = 94; s.thermal = 1
            s.topCPU = [ProcessUse(name: "ffmpeg", cpu: 0.78), ProcessUse(name: "822.YT", cpu: 0.06)]
            s.fanRPM = 3600
        case .diskFull:
            s.diskFree = 2.4e9; s.diskWrite = 21e6
            s.diskWriteHistory = (0..<120).map { i in 1.9e7 + Double((i * 5) % 7) * 6e5 }
            s.topWriters = [ProcessUse(name: "822.YT", diskWrite: 20.5e6)]
            s.fullIn = 2.4e9 / 1.1e6
        case .offline:
            s.rx = 0; s.tx = 0
            s.rxHistory = (0..<120).map { i in i < 70 ? 1.2e6 + Double(i % 5) * 2e5 : 0 }
            s.txHistory = (0..<120).map { i in i < 70 ? 3e5 : 0 }
            s.pingNet = Pinger.Stats(latency: 11, jitter: 3, loss: 0.17, samples: 300)
            s.pingNetRecent = Pinger.Stats(latency: nil, jitter: nil, loss: 0.85, samples: 60)
        }
        s.issues = Engine.evaluate(s)
        return s
    }

    static func render(_ snap: Snapshot, page: Page, shape: WidgetShape = .square,
                       size: WidgetSize = .medium, to url: URL) {
        let settings = Settings()
        settings.shape = shape
        settings.size = size
        let view = WidgetRoot()
            .environmentObject(Monitor(snapshot: snap))
            .environmentObject(settings)
            .environmentObject(WidgetUI(page: page))
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let cg = r.cgImage { writePNG(cg, url) }
    }

    static func run(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let saved = (UserDefaults.standard.string(forKey: "shape"), UserDefaults.standard.string(forKey: "size"))
        func f(_ n: String) -> URL { dir.appendingPathComponent(n + ".png") }

        // 1. Example values
        let ok = example(.ok)
        render(ok, page: .home, to: f("01_accueil_carre"))
        render(ok, page: .home, shape: .vertical, to: f("02_accueil_vertical"))
        render(ok, page: .home, shape: .horizontal, to: f("03_accueil_horizontal"))
        render(ok, page: .network, to: f("04_detail_reseau"))
        render(ok, page: .cpu, to: f("05_detail_cpu"))
        render(ok, page: .gpu, to: f("06_detail_gpu"))
        render(ok, page: .memory, to: f("07_detail_memoire"))
        render(ok, page: .disk, to: f("08_detail_disque"))
        let warm = example(.warm)
        render(warm, page: .home, to: f("09_chaud_accueil"))
        render(warm, page: .cpu, to: f("10_chaud_cpu"))
        let full = example(.diskFull)
        render(full, page: .home, to: f("11_disque_plein_accueil"))
        render(full, page: .disk, to: f("12_disque_plein_detail"))
        let off = example(.offline)
        render(off, page: .home, to: f("13_coupure_accueil"))
        render(off, page: .network, to: f("14_coupure_reseau"))
        render(ok, page: .home, size: .small, to: f("15_taille_petit"))
        render(ok, page: .home, size: .large, to: f("16_taille_grand"))

        // 2. Settings window (real window, captured)
        let host = NSHostingView(rootView: SettingsView().environmentObject(Settings()))
        host.layoutSubtreeIfNeeded()
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "Réglages de 822.STAT"
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = host
        win.center()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        if let cg = captureWindow(win.windowNumber) { writePNG(cg, f("17_reglages")) }
        win.close()

        // 3. Real measures of this machine, after 12 seconds of sampling
        let engine = Engine()
        engine.prepare()
        var live = Snapshot()
        for _ in 0..<12 {
            RunLoop.main.run(until: Date().addingTimeInterval(1.0))
            live = engine.tick()
        }
        render(live, page: .home, to: f("20_reel_accueil"))
        render(live, page: .network, to: f("21_reel_reseau"))
        render(live, page: .cpu, to: f("22_reel_cpu"))
        render(live, page: .gpu, to: f("23_reel_gpu"))
        render(live, page: .memory, to: f("24_reel_memoire"))
        render(live, page: .disk, to: f("25_reel_disque"))
        try? SelfTest.report(live).write(to: dir.appendingPathComponent("mesures.txt"), atomically: true, encoding: .utf8)

        // The real widget window, as it appears on the desktop
        let delegate = AppDelegate.shared
        delegate?.showForCapture(live)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        if let n = delegate?.widgetWindowNumber, let cg = captureWindow(n) { writePNG(cg, f("26_fenetre_reelle")) }

        UserDefaults.standard.set(saved.0, forKey: "shape")
        UserDefaults.standard.set(saved.1, forKey: "size")
    }
}
