import Foundation
import IOKit

// Reads the Mac's sensors (temperatures, fans) through the System Management Controller.
// Works without administrator rights. Keys differ between chips, so the app discovers them
// at launch: "Tp…/Te…" are CPU sensors, "Tg…" GPU sensors, "F0Ac" the first fan's speed.

private typealias SMCBytes = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                              UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                              UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                              UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)

private struct SMCVersion {
    var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0
    var release: UInt16 = 0
}
private struct SMCPLimitData {
    var version: UInt16 = 0, length: UInt16 = 0
    var cpuPLimit: UInt32 = 0, gpuPLimit: UInt32 = 0, memPLimit: UInt32 = 0
}
private struct SMCKeyInfoData {
    var dataSize: UInt32 = 0, dataType: UInt32 = 0, dataAttributes: UInt8 = 0
}
private struct SMCParam {
    var key: UInt32 = 0
    var vers = SMCVersion()
    var pLimitData = SMCPLimitData()
    var keyInfo = SMCKeyInfoData()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: SMCBytes = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

private func fourCC(_ s: String) -> UInt32 {
    s.utf8.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
}
private func fourCCString(_ v: UInt32) -> String {
    String(bytes: [UInt8(v >> 24 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)],
           encoding: .ascii) ?? "????"
}

final class SMC: @unchecked Sendable {
    private var conn: io_connect_t = 0
    private let lock = NSLock()
    private(set) var cpuKeys: [UInt32] = []
    private(set) var gpuKeys: [UInt32] = []
    private(set) var fanCount = 0
    private var types: [UInt32: (type: UInt32, size: UInt32)] = [:]
    /// Everything found at launch, for the sensors log.
    private(set) var inventory: [String] = []

    var isOpen: Bool { conn != 0 }

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var c: io_connect_t = 0
        if IOServiceOpen(service, mach_task_self_, 0, &c) == kIOReturnSuccess { conn = c }
        if conn != 0 { discover() }
    }

    deinit { if conn != 0 { IOServiceClose(conn) } }

    private func call(_ input: inout SMCParam) -> SMCParam? {
        var output = SMCParam()
        var outSize = MemoryLayout<SMCParam>.stride
        let r = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<SMCParam>.stride, &output, &outSize)
        return (r == kIOReturnSuccess && output.result == 0) ? output : nil
    }

    private func info(_ key: UInt32) -> (type: UInt32, size: UInt32)? {
        if let t = types[key] { return t }
        var input = SMCParam()
        input.key = key
        input.data8 = 9
        guard let out = call(&input) else { return nil }
        let t = (out.keyInfo.dataType, out.keyInfo.dataSize)
        types[key] = t
        return t
    }

    private func read(_ key: UInt32) -> Double? {
        guard let i = info(key), i.size > 0, i.size <= 32 else { return nil }
        var input = SMCParam()
        input.key = key
        input.keyInfo.dataSize = i.size
        input.data8 = 5
        guard let out = call(&input) else { return nil }
        let b = withUnsafeBytes(of: out.bytes) { Array($0.prefix(Int(i.size))) }
        switch fourCCString(i.type) {
        case "flt ":
            guard b.count >= 4 else { return nil }
            return Double(b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        case "sp78":
            guard b.count >= 2 else { return nil }
            return Double(Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))) / 256
        case "fpe2":
            guard b.count >= 2 else { return nil }
            return Double(UInt16(b[0]) << 8 | UInt16(b[1])) / 4
        case "ui8 ":
            return b.first.map { Double($0) }
        case "ui16":
            guard b.count >= 2 else { return nil }
            return Double(UInt16(b[0]) << 8 | UInt16(b[1]))
        case "ui32":
            guard b.count >= 4 else { return nil }
            return Double(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
        default:
            return nil
        }
    }

    private func key(at index: UInt32) -> UInt32? {
        var input = SMCParam()
        input.data8 = 8
        input.data32 = index
        return call(&input)?.key
    }

    /// Lists every key once and keeps the temperature sensors that give believable values.
    private func discover() {
        guard let count = read(fourCC("#KEY")), count > 0, count < 10000 else { return }
        var cpu: [UInt32] = [], gpu: [UInt32] = []
        for i in 0..<UInt32(count) {
            guard let k = key(at: i) else { continue }
            let name = fourCCString(k)
            guard name.hasPrefix("T") else { continue }
            guard let v = read(k) else { continue }
            inventory.append("\(name) = \(String(format: "%.1f", v))")
            guard v > 5, v < 125 else { continue }
            if name.hasPrefix("Tp") || name.hasPrefix("Te") || name.hasPrefix("TC") { cpu.append(k) }
            else if name.hasPrefix("Tg") || name.hasPrefix("TG") { gpu.append(k) }
        }
        cpuKeys = cpu
        gpuKeys = gpu
        fanCount = Int(read(fourCC("FNum")) ?? 0)
        inventory.append("FNum = \(fanCount)")
    }

    private func average(_ keys: [UInt32]) -> (avg: Double, max: Double)? {
        let values = keys.compactMap { read($0) }.filter { $0 > 5 && $0 < 125 }
        guard !values.isEmpty else { return nil }
        return (values.reduce(0, +) / Double(values.count), values.max() ?? 0)
    }

    struct Reading {
        var cpuTemp: Double?
        var cpuTempMax: Double?
        var gpuTemp: Double?
        var fanRPM: Double?
        var fanMaxRPM: Double?
    }

    func sample() -> Reading {
        lock.lock(); defer { lock.unlock() }
        guard conn != 0 else { return Reading() }
        var r = Reading()
        if let c = average(cpuKeys) { r.cpuTemp = c.avg; r.cpuTempMax = c.max }
        if let g = average(gpuKeys) { r.gpuTemp = g.avg }
        if fanCount > 0 {
            r.fanRPM = read(fourCC("F0Ac"))
            r.fanMaxRPM = read(fourCC("F0Mx"))
        }
        return r
    }
}
