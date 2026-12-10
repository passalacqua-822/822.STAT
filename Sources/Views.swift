import SwiftUI
import AppKit
import IOKit

// MARK: - Look

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
    static let widgetBg = Color(hex: 0x1c1c1e)
    static let tileBg = Color(hex: 0x2c2c2e)
    static let good = Color(hex: 0x30d158)
    static let warn = Color(hex: 0xff9f0a)
    static let bad = Color(hex: 0xff453a)
    static let upload = Color(hex: 0x64d2ff)
    static let soft = Color.white.opacity(0.72)
    static let hint = Color.white.opacity(0.48)
}

extension Level {
    var color: Color { self == .bad ? .bad : self == .warn ? .warn : .good }
}

/// Colour for a 0...1 load: green, orange above 70 %, red above 90 %.
func loadColor(_ v: Double) -> Color { v >= 0.9 ? .bad : v >= 0.7 ? .warn : .good }

extension Snapshot {
    func levelOf(_ keys: [String]) -> Level { issues.filter { keys.contains($0.key) }.map(\.level).max() ?? .ok }
    var networkLevel: Level { levelOf(["net"]) }
    var cpuLevel: Level { levelOf(["thermal", "temp", "cpu"]) }
    var gpuLevel: Level { max(levelOf(["thermal"]), (gpu.utilization ?? 0) >= 0.9 ? .warn : .ok) }
    var memoryLevel: Level { levelOf(["memory"]) }
    var diskLevel: Level { levelOf(["disk"]) }
    var internetLatencyText: String { pingNetRecent.samples >= 5 && pingNetRecent.loss >= 0.5 ? "pas de réponse" : Fmt.ms(pingNet.latency) }
    var boxLatencyText: String { pingBox.samples >= 5 && pingBox.loss >= 0.5 ? "pas de réponse" : Fmt.ms(pingBox.latency) }
    var cpuAverage: Double? { cpuHistory.count >= 10 ? cpuHistory.suffix(60).reduce(0, +) / Double(cpuHistory.suffix(60).count) : nil }
}

/// Model name shown in the header ("Mac mini").
enum MachineName {
    static let value: String = {
        let e = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        defer { if e != 0 { IOObjectRelease(e) } }
        if e != 0, let d = IORegistryEntryCreateCFProperty(e, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data {
            var s = String(decoding: d, as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespaces))
            if let r = s.range(of: " (") { s = String(s[..<r.lowerBound]) }
            if !s.isEmpty { return s }
        }
        return "Mac"
    }()
}

// MARK: - Pixel smiley

struct PixelSmiley: View {
    var level: Level
    var size: CGFloat

    private static let face = ["..XXXX..", ".XXXXXX.", "XXXXXXXX", "XXXXXXXX",
                               "XXXXXXXX", "XXXXXXXX", ".XXXXXX.", "..XXXX.."]
    private static let eyes = [(2, 2), (2, 3), (5, 2), (5, 3)]
    private var mouth: [(Int, Int)] {
        switch level {
        case .ok: return [(1, 5), (6, 5), (2, 6), (3, 6), (4, 6), (5, 6)]      // smile
        case .warn: return [(2, 5), (3, 5), (4, 5), (5, 5)]                     // flat
        case .bad: return [(3, 5), (4, 5), (2, 6), (5, 6)]                      // frown
        }
    }

    var body: some View {
        let color = level.color
        let features = Self.eyes + mouth
        Canvas { ctx, sz in
            let p = sz.width / 8
            for (y, row) in Self.face.enumerated() {
                for (x, c) in row.enumerated() where c == "X" {
                    let dark = features.contains { $0.0 == x && $0.1 == y }
                    let r = CGRect(x: CGFloat(x) * p, y: CGFloat(y) * p, width: p + 0.35, height: p + 0.35)
                    ctx.fill(Path(r), with: .color(dark ? .widgetBg : color))
                }
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Small pieces

struct Dot: View {
    var color: Color
    var body: some View { Circle().fill(color).frame(width: 7, height: 7) }
}

struct Bar: View {
    var value: Double
    var color: Color
    var height: CGFloat = 5
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule().fill(color).frame(width: max(height, g.size.width * CGFloat(min(max(value, 0), 1))))
            }
        }
        .frame(height: height)
    }
}

/// Line chart of recent values, filled underneath.
struct Sparkline: View {
    var values: [Double]
    var color: Color
    var maxValue: Double? = nil
    var points: Int = 60

    var body: some View {
        Canvas { ctx, sz in
            let v = Array(values.suffix(points))
            guard v.count > 1 else { return }
            let top = max(maxValue ?? (v.max() ?? 1), 1e-9) * (maxValue == nil ? 1.15 : 1)
            let step = sz.width / CGFloat(points - 1)
            let x0 = sz.width - CGFloat(v.count - 1) * step
            var line = Path()
            for (i, val) in v.enumerated() {
                let pt = CGPoint(x: x0 + CGFloat(i) * step, y: sz.height - sz.height * CGFloat(min(val / top, 1)))
                if i == 0 { line.move(to: pt) } else { line.addLine(to: pt) }
            }
            var fill = line
            fill.addLine(to: CGPoint(x: sz.width, y: sz.height))
            fill.addLine(to: CGPoint(x: x0, y: sz.height))
            fill.closeSubpath()
            ctx.fill(fill, with: .linearGradient(Gradient(colors: [color.opacity(0.35), color.opacity(0.02)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: 0, y: sz.height)))
            ctx.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
    }
}

/// Chart of the last 2 minutes, used by the detail views.
struct HistoryChart: View {
    var series: [(values: [Double], color: Color)]
    var maxValue: Double
    var points: Int = 120
    var caption: String

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.tileBg)
            ZStack {
                ForEach(series.indices, id: \.self) { i in
                    Sparkline(values: series[i].values, color: series[i].color, maxValue: maxValue, points: points)
                }
            }
            .padding(.horizontal, 8).padding(.top, 17).padding(.bottom, 6)
            HStack {
                Text("2 dernières minutes")
                Spacer()
                Text(caption)
            }
            .font(.system(size: 9)).foregroundColor(.hint)
            .padding(.horizontal, 9).padding(.top, 4)
        }
    }
}

struct Tile<Content: View>: View {
    var action: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @State private var hover = false

    var body: some View {
        content()
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.tileBg).brightness(hover && action != nil ? 0.05 : 0))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .onHover { hover = $0 }
            .onTapGesture { action?() }
    }
}

struct TileHeader: View {
    var title: String
    var level: Level
    var body: some View {
        HStack(spacing: 5) {
            Dot(color: level.color)
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundColor(.soft)
        }
    }
}

struct BigValue: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: 19, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundColor(.white)
            .lineLimit(1).minimumScaleFactor(0.6)
    }
}

struct SubText: View {
    var text: String
    var body: some View {
        Text(text).font(.system(size: 10)).foregroundColor(.hint).lineLimit(1).minimumScaleFactor(0.7)
    }
}

// MARK: - Home (the 4 tiles)

struct HomeView: View {
    var shape: WidgetShape
    @EnvironmentObject var monitor: Monitor
    @EnvironmentObject var ui: WidgetUI

    var body: some View {
        let s = monitor.snap
        VStack(alignment: .leading, spacing: 10) {
            header(s)
            switch shape {
            case .square:
                VStack(spacing: 8) {
                    HStack(spacing: 8) { network(s); cpu(s) }
                    HStack(spacing: 8) { gpu(s); MemDiskTile(stacked: true) }
                }
            case .vertical:
                VStack(spacing: 8) { network(s); cpu(s); gpu(s); MemDiskTile(stacked: false) }
            case .horizontal:
                HStack(spacing: 8) { network(s); cpu(s); gpu(s); MemDiskTile(stacked: true) }
            }
        }
        .padding(12)
    }

    private func header(_ s: Snapshot) -> some View {
        HStack(spacing: 10) {
            PixelSmiley(level: s.level, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(s.headline).font(.system(size: 15, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                Text("822.STAT · \(MachineName.value)").font(.system(size: 10)).foregroundColor(.hint).lineLimit(1)
            }
            Spacer(minLength: 0)
            GearButton()
        }
        .frame(height: 32)
    }

    private func network(_ s: Snapshot) -> some View {
        Tile(action: { ui.go(.network) }) {
            VStack(alignment: .leading, spacing: 3) {
                TileHeader(title: "Réseau", level: s.networkLevel)
                BigValue(text: "↓ " + Fmt.bits(s.rx))
                SubText(text: "↑ \(Fmt.bits(s.tx)) · \(s.internetLatencyText)")
                Spacer(minLength: 2)
                Sparkline(values: s.rxHistory, color: s.networkLevel.color).frame(height: 22)
            }
        }
    }

    private func cpu(_ s: Snapshot) -> some View {
        Tile(action: { ui.go(.cpu) }) {
            VStack(alignment: .leading, spacing: 3) {
                TileHeader(title: "CPU", level: s.cpuLevel)
                BigValue(text: s.cpu.map(Fmt.percent) ?? "—")
                SubText(text: Fmt.temp(s.cpuTemp) + (s.thermal > 0 ? " · ralenti" : ""))
                Spacer(minLength: 2)
                Sparkline(values: s.cpuHistory, color: s.cpuLevel.color, maxValue: 1).frame(height: 22)
            }
        }
    }

    private func gpu(_ s: Snapshot) -> some View {
        Tile(action: { ui.go(.gpu) }) {
            VStack(alignment: .leading, spacing: 3) {
                TileHeader(title: "GPU", level: s.gpuLevel)
                BigValue(text: s.gpu.utilization.map(Fmt.percent) ?? "—")
                SubText(text: [s.gpuTemp.map { Fmt.temp($0) }, s.gpu.memory.map(Fmt.memory)].compactMap { $0 }.joined(separator: " · "))
                Spacer(minLength: 2)
                Sparkline(values: s.gpuHistory, color: s.gpuLevel.color, maxValue: 1, points: 30).frame(height: 22)
            }
        }
    }
}

/// Small grey gear in the free corner: opens the settings.
struct GearButton: View {
    @State private var hover = false
    var body: some View {
        Image(systemName: "gearshape.fill")
            .font(.system(size: 14, weight: .medium))
            .foregroundColor(.white.opacity(hover ? 0.75 : 0.38))
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .onTapGesture { AppDelegate.shared?.openSettings() }
            .help("Réglages")
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

struct MemDiskTile: View {
    var stacked: Bool
    @EnvironmentObject var monitor: Monitor
    @EnvironmentObject var ui: WidgetUI
    @State private var hoverTop = false
    @State private var hoverBottom = false

    var body: some View {
        let s = monitor.snap
        let memUsed = s.memory.total > 0 ? s.memory.used / s.memory.total : 0
        let diskUsed = (s.diskTotal ?? 0) > 0 ? 1 - (s.diskFree ?? 0) / (s.diskTotal ?? 1) : 0
        let pressure = s.memory.pressure >= 4 ? "pression critique" : s.memory.pressure == 2 ? "pression élevée" : "pression normale"
        let memSub = stacked ? "\(pressure) · \(Fmt.memory(s.memory.total))" : "sur \(Fmt.memory(s.memory.total))"
        let diskSub = s.fullIn.map { "plein dans " + Fmt.duration($0).replacingOccurrences(of: "environ ", with: "~") }
            ?? (stacked ? "libres sur \(s.diskTotal.map(Fmt.bytes) ?? "—")" : "libres")
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 9)) : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        layout {
            half(title: "Mémoire", level: s.memoryLevel, value: Fmt.memory(s.memory.used), fraction: memUsed,
                 barColor: s.memoryLevel.color, sub: memSub, hover: $hoverTop) { ui.go(.memory) }
            half(title: "Disque", level: s.diskLevel, value: s.diskFree.map(Fmt.bytes) ?? "—", fraction: diskUsed,
                 barColor: s.diskLevel.color, sub: diskSub, hover: $hoverBottom) { ui.go(.disk) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.tileBg))
    }

    private func half(title: String, level: Level, value: String, fraction: Double, barColor: Color,
                      sub: String, hover: Binding<Bool>, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if stacked {
                HStack(spacing: 4) {
                    TileHeader(title: title, level: level)
                    Spacer(minLength: 2)
                    Text(value).font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundColor(.white).lineLimit(1).minimumScaleFactor(0.7)
                }
            } else {
                TileHeader(title: title, level: level)
                BigValue(text: value)
            }
            Bar(value: fraction, color: barColor)
            SubText(text: sub)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .opacity(hover.wrappedValue ? 0.85 : 1)
        .onHover { hover.wrappedValue = $0 }
        .onTapGesture(perform: action)
    }
}

// MARK: - Detail views

struct DetailFrame<Content: View>: View {
    var title: String
    var level: Level
    @ViewBuilder var content: () -> Content
    @EnvironmentObject var ui: WidgetUI

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("‹ Retour")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(Color.tileBg))
                    .contentShape(Capsule())
                    .onTapGesture { ui.go(.home) }
                Spacer()
                HStack(spacing: 6) {
                    Text(title).font(.system(size: 14, weight: .semibold)).foregroundColor(.white)
                    PixelSmiley(level: level, size: 20)
                }
            }
            content()
            Spacer(minLength: 0)
        }
        .padding(12)
    }
}

/// "Label ........ value" with an optional grey explanation under it.
struct InfoRow: View {
    var label: String
    var value: String
    var valueColor: Color = .white
    var hint: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(.system(size: 11)).foregroundColor(.soft).lineLimit(1)
                Spacer(minLength: 6)
                Text(value).font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                    .foregroundColor(valueColor).lineLimit(1).minimumScaleFactor(0.7)
            }
            if let hint { Text(hint).font(.system(size: 9.5)).foregroundColor(.hint).lineLimit(1).minimumScaleFactor(0.75) }
        }
    }
}

/// A big percentage with its bar and a grey explanation ("Puissance utilisée").
struct LoadBlock: View {
    var title: String
    var value: Double?
    var hint: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 11)).foregroundColor(.soft)
                Spacer()
                Text(value.map(Fmt.percent) ?? "—").font(.system(size: 17, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundColor(.white)
            }
            Bar(value: value ?? 0, color: loadColor(value ?? 0), height: 6)
            Text(hint).font(.system(size: 9.5)).foregroundColor(.hint).lineLimit(1).minimumScaleFactor(0.75)
        }
    }
}

struct Conclusion: View {
    var text: String
    var level: Level
    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Dot(color: level.color).padding(.top, 4)
            Text(text).font(.system(size: 10.5)).foregroundColor(.white.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(3).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.tileBg))
    }
}

func appsLine(_ list: [(String, String)]) -> String {
    list.isEmpty ? "rien de notable" : list.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
}

struct NetworkDetail: View {
    @EnvironmentObject var monitor: Monitor
    var body: some View {
        let s = monitor.snap
        DetailFrame(title: "Réseau", level: s.networkLevel) {
            let top = max((s.rxHistory + s.txHistory).max() ?? 0, 125_000)
            HistoryChart(series: [(s.txHistory, .upload), (s.rxHistory, .good)], maxValue: top * 1.15,
                         caption: "max \(Fmt.bits(top))").frame(height: 56)
            HStack(alignment: .firstTextBaseline) {
                Text("↓ \(Fmt.bits(s.rx))").font(.system(size: 14, weight: .semibold, design: .rounded)).foregroundColor(.good)
                + Text("  · pic \(Fmt.bits(s.rxPeak))").font(.system(size: 10.5)).foregroundColor(.hint)
                Spacer()
                Text("↑ \(Fmt.bits(s.tx))").font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundColor(.upload)
            }
            .monospacedDigit()
            VStack(spacing: 5) {
                InfoRow(label: "Connexion", value: [s.link.kind, s.link.speed.map(Fmt.link)].compactMap { $0 }.joined(separator: " · "))
                InfoRow(label: "Ping box · internet", value: "\(s.boxLatencyText) · \(s.internetLatencyText)")
                InfoRow(label: "Variation · pertes (5 min)",
                        value: "\(s.pingNet.jitter.map { "±" + Fmt.ms($0) } ?? "—") · \(Fmt.percent(s.pingNet.loss))",
                        valueColor: s.pingNet.loss >= 0.03 ? .warn : .white)
                InfoRow(label: "DNS · total reçu", value: "\(Fmt.ms(s.dns)) · \(Fmt.bytes(s.rxSession))")
            }
            Conclusion(text: Explain.network(s), level: s.networkLevel)
        }
    }
}

struct CPUDetail: View {
    @EnvironmentObject var monitor: Monitor
    var body: some View {
        let s = monitor.snap
        DetailFrame(title: "CPU", level: s.cpuLevel) {
            LoadBlock(title: "Puissance utilisée", value: s.cpu, hint: Explain.loadHint(now: s.cpu, average: s.cpuAverage))
            HistoryChart(series: [(s.cpuHistory, s.cpuLevel.color)], maxValue: 1, caption: "100 %").frame(height: 40)
            VStack(spacing: 6) {
                InfoRow(label: "Température",
                        value: Fmt.temp(s.cpuTemp) + (s.cpuTempPeak.map { " · pic \(Int($0.rounded()))" } ?? ""),
                        valueColor: (s.cpuTemp ?? 0) >= 88 ? .warn : .white,
                        hint: "Normal jusqu'à 90 °C · au-delà, macOS le ralentit")
                InfoRow(label: "Vitesse", value: Explain.speed(s.thermal),
                        valueColor: s.thermal >= 2 ? .bad : s.thermal == 1 ? .warn : .white,
                        hint: Explain.fan(s))
                InfoRow(label: "Ce qui l'occupe",
                        value: appsLine(s.topCPU.filter { $0.cpu >= 0.01 }.prefix(2).map { ($0.name, Fmt.percent($0.cpu)) }))
            }
            Conclusion(text: Explain.cpu(s), level: s.cpuLevel)
        }
    }
}

struct GPUDetail: View {
    @EnvironmentObject var monitor: Monitor
    var body: some View {
        let s = monitor.snap
        DetailFrame(title: "GPU", level: s.gpuLevel) {
            LoadBlock(title: "Puissance utilisée", value: s.gpu.utilization,
                      hint: "Affichage, vidéo, montage, effets et jeux passent par ici")
            HistoryChart(series: [(s.gpuHistory, s.gpuLevel.color)], maxValue: 1, points: 60, caption: "100 %").frame(height: 40)
            VStack(spacing: 6) {
                InfoRow(label: "Température", value: Fmt.temp(s.gpuTemp),
                        valueColor: (s.gpuTemp ?? 0) >= 88 ? .warn : .white,
                        hint: "Normal jusqu'à 90 °C · au-delà, macOS le ralentit")
                InfoRow(label: "Mémoire graphique (partagée)", value: s.gpu.memory.map(Fmt.memory) ?? "—",
                        hint: "Prise sur les \(Fmt.memory(s.memory.total)) de mémoire du Mac")
                InfoRow(label: "Ce qui l'occupe",
                        value: appsLine(s.gpu.apps.filter { $0.share >= 0.01 }.prefix(2).map { ($0.name, Fmt.percent($0.share)) }))
            }
            Conclusion(text: Explain.gpu(s), level: s.gpuLevel)
        }
    }
}

struct MemoryDetail: View {
    @EnvironmentObject var monitor: Monitor
    var body: some View {
        let s = monitor.snap
        let m = s.memory
        let pressure = m.pressure >= 4 ? ("Critique", Color.bad) : m.pressure == 2 ? ("Élevée", Color.warn) : ("Normale", Color.good)
        DetailFrame(title: "Mémoire", level: s.memoryLevel) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Utilisée").font(.system(size: 11)).foregroundColor(.soft)
                    Spacer()
                    Text("\(Fmt.memory(m.used)) / \(Fmt.memory(m.total))").font(.system(size: 17, weight: .semibold, design: .rounded))
                        .monospacedDigit().foregroundColor(.white)
                }
                Bar(value: m.total > 0 ? m.used / m.total : 0, color: pressure.1, height: 6)
                Text("Apps \(Fmt.memory(m.appMemory)) · système \(Fmt.memory(m.wired)) · compressée \(Fmt.memory(m.compressed))")
                    .font(.system(size: 9.5)).foregroundColor(.hint).lineLimit(1).minimumScaleFactor(0.75)
            }
            HistoryChart(series: [(s.memHistory, pressure.1)], maxValue: max(m.total, 1), points: 60,
                         caption: Fmt.memory(m.total)).frame(height: 40)
            VStack(spacing: 6) {
                InfoRow(label: "Pression", value: pressure.0, valueColor: pressure.1,
                        hint: "C'est elle qui dit s'il manque vraiment de la mémoire")
                InfoRow(label: "Disque utilisé en renfort", value: m.swap < 1e6 ? "aucun" : Fmt.memory(m.swap),
                        valueColor: m.swap > 2e9 ? .warn : .white,
                        hint: "Plus c'est haut, plus le Mac ralentit")
                InfoRow(label: "Ce qui l'occupe",
                        value: appsLine(s.topMemory.prefix(2).map { ($0.name, Fmt.memory($0.memory)) }))
            }
            Conclusion(text: Explain.memory(s), level: s.memoryLevel)
        }
    }
}

struct DiskDetail: View {
    @EnvironmentObject var monitor: Monitor
    var body: some View {
        let s = monitor.snap
        let free = s.diskFree ?? 0, total = s.diskTotal ?? 0
        DetailFrame(title: "Disque", level: s.diskLevel) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Espace libre").font(.system(size: 11)).foregroundColor(.soft)
                    Spacer()
                    Text(Fmt.bytes(free)).font(.system(size: 17, weight: .semibold, design: .rounded))
                        .monospacedDigit().foregroundColor(s.diskLevel == .ok ? .white : s.diskLevel.color)
                }
                Bar(value: total > 0 ? 1 - free / total : 0, color: s.diskLevel.color, height: 6)
                Text("sur \(Fmt.bytes(total)) · \(Fmt.bytes(max(total - free, 0))) occupés")
                    .font(.system(size: 9.5)).foregroundColor(.hint)
            }
            let wTop = max(s.diskWriteHistory.max() ?? 0, 1e6)
            HistoryChart(series: [(s.diskWriteHistory, s.diskLevel.color)], maxValue: wTop * 1.15,
                         caption: "écriture max \(Fmt.rate(wTop))").frame(height: 40)
            VStack(spacing: 6) {
                InfoRow(label: "Écriture · lecture",
                        value: "\(s.diskWrite.map(Fmt.rate) ?? "—") · \(s.diskRead.map(Fmt.rate) ?? "—")")
                InfoRow(label: "Plein dans", value: s.fullIn.map(Fmt.duration) ?? "pas de baisse",
                        valueColor: (s.fullIn ?? .infinity) < 3600 ? .warn : .white,
                        hint: "Au rythme des 3 dernières minutes")
                InfoRow(label: "Ce qui écrit",
                        value: appsLine(s.topWriters.prefix(2).map { ($0.name, Fmt.rate($0.diskWrite)) }))
            }
            Conclusion(text: Explain.disk(s), level: s.diskLevel)
        }
    }
}

// MARK: - Explanations (built from the measures)

enum Explain {
    static func loadHint(now: Double?, average: Double?) -> String {
        let avg = average.map { "moyenne 1 min \(Fmt.percent($0))" }
        let v = average ?? now ?? 0
        let meaning = v < 0.3 ? "large marge" : v < 0.7 ? "occupé mais à l'aise" : v < 0.9 ? "très chargé" : "à fond, le reste attend"
        return [avg, meaning].compactMap { $0 }.joined(separator: " · ")
    }

    static func speed(_ thermal: Int) -> String {
        switch thermal {
        case 0: return "100 % · pas ralenti"
        case 1: return "légèrement freiné"
        case 2: return "ralenti pour refroidir"
        default: return "fortement ralenti"
        }
    }

    static func fan(_ s: Snapshot) -> String {
        guard let rpm = s.fanRPM else { return "macOS freine la puce seulement si elle chauffe trop" }
        let share = (s.fanMax ?? 0) > 0 ? " (\(Fmt.percent(rpm / s.fanMax!)) du max)" : ""
        let n = NumberFormatter(); n.locale = Locale(identifier: "fr_FR"); n.numberStyle = .decimal
        return "Ventilateur \(n.string(from: NSNumber(value: Int(rpm))) ?? "\(Int(rpm))") tr/min\(share)"
    }

    static func network(_ s: Snapshot) -> String {
        guard s.link.interface != nil else { return "Aucune connexion active : branche le câble ou connecte le Wi-Fi." }
        let net = s.pingNetRecent, box = s.pingBox
        if net.samples < 10 { return "Mesure en cours… (quelques secondes)" }
        if net.loss >= 0.5 {
            return box.samples >= 10 && box.loss < 0.1
                ? "Internet est coupé mais la box répond : le problème vient de la ligne ou de l'opérateur. Redémarre la box."
                : "Le Mac ne joint plus la box : vérifie le câble, le Wi-Fi ou que la box est allumée."
        }
        if box.samples >= 10 && (box.loss >= 0.03 || (box.latency ?? 0) > 30) {
            return "La liaison Mac ↔ box est faible (\(Fmt.percent(box.loss)) de pertes, \(Fmt.ms(box.latency))) : câble ou Wi-Fi à vérifier."
        }
        if net.loss >= 0.03 {
            return "\(Fmt.percent(net.loss)) des paquets se perdent après la box : appels vidéo et jeux peuvent hacher."
        }
        if (net.jitter ?? 0) > 40 { return "La réactivité varie beaucoup (±\(Fmt.ms(net.jitter))) : connexion irrégulière." }
        if (net.latency ?? 0) > 120 { return "Internet répond lentement (\(Fmt.ms(net.latency))) : la ligne est saturée ou lointaine." }
        var t = "Ligne saine : \(Fmt.ms(net.latency)), aucune perte sur 5 min."
        if let speed = s.link.speed, speed > 0, s.rx > 250_000 {
            let use = s.rx * 8 / speed
            if use >= 0.8 {
                t = "Ligne saine, mais ton lien \(s.link.kind) est presque plein (\(Fmt.percent(use))) : c'est lui qui limite."
            } else {
                t = "Ligne saine. Le débit actuel n'utilise que \(Fmt.percent(use)) de ton lien : la limite vient du site ou de ton abonnement."
            }
        }
        return t
    }

    static func cpu(_ s: Snapshot) -> String {
        // Only name an app when it really explains the load (system processes are not all visible).
        let top = s.topCPU.first.flatMap { $0.cpu >= max(0.05, 0.3 * (s.cpu ?? 0)) ? $0 : nil }
        let who = top.map { "\($0.name) (\(Fmt.percent($0.cpu)))" }
        let free = Fmt.percent(max(0, 1 - (s.cpu ?? 0)))
        if s.thermal >= 2 { return "Le Mac se ralentit pour refroidir\(who.map { " : \($0) fait chauffer la puce" } ?? ""). Laisse-le souffler." }
        if (s.cpuTemp ?? 0) >= 88 { return "Très chaud (\(Fmt.temp(s.cpuTemp)))\(who.map { " à cause de \($0)" } ?? "") : évite d'ajouter des tâches lourdes." }
        if (s.cpuAverage ?? 0) > 0.9 { return "À fond depuis 1 min\(who.map { " à cause de \($0)" } ?? "") : tout le reste ira plus lentement." }
        if (s.cpu ?? 0) > 0.6 { return "Bien occupé\(who.map { " par \($0)" } ?? ", par plusieurs tâches,") mais à l'aise : il reste \(free) de puissance." }
        return "Calme : \(free) de puissance libre.\(top.map { " Le plus gourmand : \($0.name), \(Fmt.percent($0.cpu))." } ?? "")"
    }

    static func gpu(_ s: Snapshot) -> String {
        let u = s.gpu.utilization ?? 0
        let top = s.gpu.apps.first
        if s.gpu.utilization == nil { return "Utilisation du GPU non disponible sur ce Mac." }
        if u >= 0.9 { return "À fond\(top.map { " à cause de \($0.name)" } ?? "") : rendus et exports vont ralentir." }
        if u >= 0.4 { return "Bien utilisé\(top.map { " par \($0.name)" } ?? "") : il reste \(Fmt.percent(1 - u)) de marge." }
        if let top, top.name != "Affichage des écrans" { return "Au calme : \(top.name) s'en sert un peu, l'essentiel est libre." }
        return "Au repos : seul l'affichage des écrans l'utilise."
    }

    static func memory(_ s: Snapshot) -> String {
        let m = s.memory
        let avail = max(0, m.total - m.used)
        let top = s.topMemory.first
        if m.pressure >= 4 { return "Saturée : le Mac se sert du disque. Ferme \(top.map { "\($0.name) (\(Fmt.memory($0.memory)))" } ?? "des apps") pour retrouver de la fluidité." }
        if m.pressure == 2 { return "Ça commence à serrer : fermer \(top.map { "\($0.name) libérerait \(Fmt.memory($0.memory))" } ?? "une app aiderait")." }
        if m.swap > 2e9 { return "Ça va, mais \(Fmt.memory(m.swap)) ont été mis sur le disque plus tôt : redémarrer les apps lourdes les rapatrie." }
        return "Large marge : encore ~\(Fmt.memory(avail)) disponibles pour ouvrir d'autres apps sans ralentir."
    }

    static func disk(_ s: Snapshot) -> String {
        guard let free = s.diskFree else { return "Espace disque non lu." }
        let writer = s.topWriters.first?.name
        if let t = s.fullIn, t < 3600 {
            return "Plus que \(Fmt.bytes(free))\(writer.map { " et \($0) le remplit" } ?? "") : plein dans \(Fmt.duration(t)). Libère de la place maintenant."
        }
        if free < 3e9 { return "Plus que \(Fmt.bytes(free)) : téléchargements et exports vont échouer. Libère de la place." }
        if free < 10e9 { return "Moins de 10 Go libres : un gros téléchargement ou un export peut échouer." }
        if let w = s.diskWrite, w > 50e6 { return "Assez de place. \(writer ?? "Une app") écrit beaucoup en ce moment (\(Fmt.rate(w)))." }
        return "Assez de place : \(Fmt.bytes(free)) libres."
    }
}

// MARK: - Root

struct WidgetRoot: View {
    @EnvironmentObject var monitor: Monitor
    @EnvironmentObject var settings: Settings
    @EnvironmentObject var ui: WidgetUI

    var body: some View {
        let shape = ui.page == .home ? settings.shape : .square
        let base = shape.base
        let k = settings.size.scale
        page(shape)
            .frame(width: base.width, height: base.height, alignment: .topLeading)
            .background(Color.widgetBg)
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
            .scaleEffect(k, anchor: .topLeading)
            .frame(width: base.width * k, height: base.height * k, alignment: .topLeading)
            .environment(\.colorScheme, .dark)
            .simultaneousGesture(DragGesture(minimumDistance: 4)
                .onChanged { _ in AppDelegate.shared?.dragWidget() }
                .onEnded { _ in AppDelegate.shared?.endDrag() })
            .contextMenu {
                Button("Réglages…") { AppDelegate.shared?.openSettings() }
                Button("Replacer en bas à gauche") { AppDelegate.shared?.resetPosition() }
                Divider()
                Button("Quitter 822.STAT") { NSApp.terminate(nil) }
            }
            .task(id: ui.page) {
                // Back to the tiles 30 seconds after opening a detail.
                guard ui.page != .home else { return }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if !Task.isCancelled { ui.go(.home) }
            }
    }

    @ViewBuilder private func page(_ shape: WidgetShape) -> some View {
        switch ui.page {
        case .home: HomeView(shape: shape)
        case .network: NetworkDetail()
        case .cpu: CPUDetail()
        case .gpu: GPUDetail()
        case .memory: MemoryDetail()
        case .disk: DiskDetail()
        }
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @EnvironmentObject var settings: Settings

    var body: some View {
        Form {
            Section {
                Picker("Forme", selection: $settings.shape) {
                    ForEach(WidgetShape.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                Picker("Taille", selection: $settings.size) {
                    ForEach(WidgetSize.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
            }
            Section {
                Picker("Position", selection: $settings.placement) {
                    ForEach(Placement.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Écran", selection: $settings.screen) {
                    ForEach(ScreenChoice.allCases) { Text($0.rawValue).tag($0) }
                }
                HStack {
                    Text("Tu peux aussi le déplacer en le faisant glisser.").font(.callout).foregroundColor(.secondary)
                    Spacer()
                    Button("Replacer en bas à gauche") { AppDelegate.shared?.resetPosition() }
                }
            }
            Section {
                Toggle("Alertes urgentes (surchauffe, disque plein, connexion coupée…)", isOn: $settings.notifications)
                Toggle("Ouvrir 822.STAT au démarrage du Mac", isOn: $settings.launchAtLogin)
            }
            Section {
                HStack {
                    Spacer()
                    Button("Quitter 822.STAT") { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}
