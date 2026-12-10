import SwiftUI
import AppKit
import UserNotifications
import ServiceManagement

// MARK: - Settings

enum WidgetShape: String, CaseIterable, Identifiable {
    case square = "Carré", vertical = "Vertical", horizontal = "Horizontal"
    var id: String { rawValue }
    var base: CGSize {
        switch self {
        case .square: return CGSize(width: 300, height: 300)
        case .vertical: return CGSize(width: 210, height: 540)
        case .horizontal: return CGSize(width: 600, height: 190)
        }
    }
}

enum WidgetSize: String, CaseIterable, Identifiable {
    case small = "Petit", medium = "Moyen", large = "Grand"
    var id: String { rawValue }
    var scale: CGFloat { self == .small ? 0.85 : self == .large ? 1.2 : 1 }
}

enum Placement: String, CaseIterable, Identifiable {
    case desktop = "Collé au bureau", top = "Toujours au premier plan"
    var id: String { rawValue }
}

enum ScreenChoice: String, CaseIterable, Identifiable {
    case secondary = "Écran secondaire", main = "Écran principal"
    var id: String { rawValue }
}

@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard
    @Published var shape: WidgetShape { didSet { d.set(shape.rawValue, forKey: "shape"); AppDelegate.shared?.layoutWidget() } }
    @Published var size: WidgetSize { didSet { d.set(size.rawValue, forKey: "size"); AppDelegate.shared?.layoutWidget() } }
    @Published var placement: Placement { didSet { d.set(placement.rawValue, forKey: "placement"); AppDelegate.shared?.layoutWidget() } }
    @Published var screen: ScreenChoice { didSet { d.set(screen.rawValue, forKey: "screen"); AppDelegate.shared?.resetPosition() } }
    @Published var notifications: Bool { didSet { d.set(notifications, forKey: "notifications") } }
    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue else { return }
            if #available(macOS 13.0, *) {
                do {
                    if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                } catch { }
            }
        }
    }

    init() {
        shape = WidgetShape(rawValue: d.string(forKey: "shape") ?? "") ?? .square
        size = WidgetSize(rawValue: d.string(forKey: "size") ?? "") ?? .medium
        placement = Placement(rawValue: d.string(forKey: "placement") ?? "") ?? .desktop
        screen = ScreenChoice(rawValue: d.string(forKey: "screen") ?? "") ?? .secondary
        notifications = d.object(forKey: "notifications") as? Bool ?? true
        if #available(macOS 13.0, *) { launchAtLogin = SMAppService.mainApp.status == .enabled } else { launchAtLogin = false }
    }
}

// MARK: - Widget window

/// Borderless rounded panel that sits on the desktop like a widget, on every Space.
final class WidgetWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Lets the first click on the widget work even when another app is active.
final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static weak var shared: AppDelegate?
    let monitor = Monitor()
    let ui = WidgetUI()
    private var window: WidgetWindow?
    private var settingsWindow: NSWindow?
    private var detailOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            Snapshots.run(to: URL(fileURLWithPath: args[i + 1], isDirectory: true))
            exit(0)
        }
        if args.contains("--selftest") {
            SelfTest.run()
            return
        }
        NSApp.setActivationPolicy(.accessory)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        monitor.start()
        makeWindow()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.layoutWidget() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    private func makeWindow() {
        let w = WidgetWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.isMovableByWindowBackground = false
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        w.delegate = self
        ui.willChange = { [weak self] page in self?.detailChanged(page != .home) }
        let root = WidgetRoot()
            .environmentObject(monitor)
            .environmentObject(Settings.shared)
            .environmentObject(ui)
        let host = ClickThroughHostingView(rootView: root)
        host.sizingOptions = []
        w.contentView = host
        window = w
        layoutWidget()
        w.orderFrontRegardless()
    }

    /// Size of the panel: the chosen shape, or a square while a detail view is open.
    private var currentSize: CGSize {
        let s = Settings.shared
        let base = detailOpen ? WidgetShape.square.base : s.shape.base
        return CGSize(width: base.width * s.size.scale, height: base.height * s.size.scale)
    }

    private var targetScreen: NSScreen? {
        let screens = NSScreen.screens
        if Settings.shared.screen == .secondary, screens.count > 1 { return screens[1] }
        return screens.first
    }

    private var savedOrigin: NSPoint? {
        guard let a = UserDefaults.standard.array(forKey: "origin") as? [Double], a.count == 2 else { return nil }
        let p = NSPoint(x: a[0], y: a[1])
        return NSScreen.screens.contains { $0.visibleFrame.insetBy(dx: -20, dy: -20).contains(p) } ? p : nil
    }

    func layoutWidget() {
        guard let w = window, let screen = targetScreen else { return }
        let size = currentSize
        let origin = savedOrigin ?? NSPoint(x: screen.visibleFrame.minX + 18, y: screen.visibleFrame.minY + 18)
        w.setFrame(NSRect(origin: origin, size: size), display: true, animate: false)
        let desktopLevel = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
        w.level = Settings.shared.placement == .top ? .floating : NSWindow.Level(rawValue: desktopLevel)
    }

    func resetPosition() {
        UserDefaults.standard.removeObject(forKey: "origin")
        layoutWidget()
    }


    private func detailChanged(_ open: Bool) {
        guard open != detailOpen else { return }
        detailOpen = open
        layoutWidget()
    }

    // Moving the widget by dragging it anywhere.
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?

    func dragWidget() {
        guard let w = window else { return }
        let m = NSEvent.mouseLocation
        if dragStart == nil { dragStart = (m, w.frame.origin) }
        guard let d = dragStart else { return }
        w.setFrameOrigin(NSPoint(x: d.origin.x + m.x - d.mouse.x, y: d.origin.y + m.y - d.mouse.y))
    }

    func endDrag() {
        dragStart = nil
        // Remember where the user put it (its bottom-left corner stays put when the size changes).
        if let w = window { UserDefaults.standard.set([Double(w.frame.minX), Double(w.frame.minY)], forKey: "origin") }
    }

    func openSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 400),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Réglages de 822.STAT"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView().environmentObject(Settings.shared))
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Build check: shows the real widget window with given values (no sampling).
    func showForCapture(_ snap: Snapshot) {
        monitor.snap = snap
        if window == nil { makeWindow() }
    }

    var widgetWindowNumber: Int? { window?.windowNumber }

    func openSensorLog() {
        let f = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/822.STAT/capteurs.txt")
        if let f, FileManager.default.fileExists(atPath: f.path) { NSWorkspace.shared.activateFileViewerSelecting([f]) }
    }
}

/// Which view the widget shows (shared so the screenshots can pick one).
@MainActor
final class WidgetUI: ObservableObject {
    @Published private(set) var page: Page = .home
    var willChange: ((Page) -> Void)?

    init(page: Page = .home) { self.page = page }

    func go(_ p: Page) {
        guard p != page else { return }
        willChange?(p)
        page = p
    }
}

enum Page: Equatable {
    case home, network, cpu, gpu, memory, disk
}

@main
enum Main {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

// MARK: - Self test (build check): samples for a few seconds and prints what was measured.

enum SelfTest {
    @MainActor static func run() {
        let e = Engine()
        e.prepare()
        var s = Snapshot()
        for _ in 0..<8 {
            Thread.sleep(forTimeInterval: 1)
            s = e.tick()
        }
        print(report(s)); fflush(stdout)
        exit(0)
    }

    static func report(_ s: Snapshot) -> String {
        let lines: [String] = [
            "Modèle \(MachineName.value)",
            "CPU \(s.cpu.map(Fmt.percent) ?? "—") temp \(Fmt.temp(s.cpuTemp)) pic \(Fmt.temp(s.cpuTempPeak)) thermal \(s.thermal) top \(s.topCPU.map { "\($0.name) \(Fmt.percent($0.cpu))" })",
            "GPU \(s.gpu.utilization.map(Fmt.percent) ?? "—") mem \(s.gpu.memory.map(Fmt.bytes) ?? "—") temp \(Fmt.temp(s.gpuTemp)) apps \(s.gpu.apps.map { "\($0.name) \(Fmt.percent($0.share))" })",
            "RAM \(Fmt.memory(s.memory.used)) / \(Fmt.memory(s.memory.total)) apps \(Fmt.memory(s.memory.appMemory)) wired \(Fmt.memory(s.memory.wired)) compr \(Fmt.memory(s.memory.compressed)) pressure \(s.memory.pressure) swap \(Fmt.memory(s.memory.swap)) top \(s.topMemory.map { "\($0.name) \(Fmt.memory($0.memory))" })",
            "DISK free \(s.diskFree.map(Fmt.bytes) ?? "—") / \(s.diskTotal.map(Fmt.bytes) ?? "—") read \(s.diskRead.map(Fmt.rate) ?? "—") write \(s.diskWrite.map(Fmt.rate) ?? "—") writers \(s.topWriters.map(\.name))",
            "NET \(s.link.interface ?? "—") \(s.link.kind) \(s.link.speed.map(Fmt.link) ?? "—") router \(s.link.router ?? "—") rx \(Fmt.bits(s.rx)) tx \(Fmt.bits(s.tx)) session \(Fmt.bytes(s.rxSession))",
            "PING box \(Fmt.ms(s.pingBox.latency)) loss \(Fmt.percent(s.pingBox.loss)) (\(s.pingBox.samples)) · internet \(Fmt.ms(s.pingNet.latency)) ±\(Fmt.ms(s.pingNet.jitter)) loss \(Fmt.percent(s.pingNet.loss)) (\(s.pingNet.samples)) · DNS \(Fmt.ms(s.dns))",
            "FAN \(s.fanRPM.map { "\(Int($0))" } ?? "—") / \(s.fanMax.map { "\(Int($0))" } ?? "—")",
            "ISSUES \(s.issues.map { "\($0.title) (\($0.level))" })",
            "HEADLINE \(s.headline)",
        ]
        return lines.joined(separator: "\n")
    }
}
