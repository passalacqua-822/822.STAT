import Foundation
import AppKit
import IOKit
import SystemConfiguration
import Darwin

// MARK: - CPU

final class CPUSampler {
    private var previous: [(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)] = []

    /// Total CPU use (0...1) and the use of each core, since the previous call.
    func sample() -> (total: Double, user: Double, system: Double, cores: [Double])? {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        var now: [(UInt64, UInt64, UInt64, UInt64)] = []
        for i in 0..<Int(count) {
            let base = Int(CPU_STATE_MAX) * i
            now.append((UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)])),
                        UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)])),
                        UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)])),
                        UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))))
        }
        defer { previous = now.map { (user: $0.0, system: $0.1, idle: $0.2, nice: $0.3) } }
        guard previous.count == now.count else { return nil }
        var cores: [Double] = []
        var tu = 0.0, ts = 0.0, tt = 0.0
        for (p, n) in zip(previous, now) {
            let u = Double(n.0 &- p.user) + Double(n.3 &- p.nice)
            let s = Double(n.1 &- p.system)
            let idle = Double(n.2 &- p.idle)
            let t = u + s + idle
            cores.append(t > 0 ? (u + s) / t : 0)
            tu += u; ts += s; tt += t
        }
        guard tt > 0 else { return nil }
        return ((tu + ts) / tt, tu / tt, ts / tt, cores)
    }
}

// MARK: - Memory

struct MemoryReading {
    var used: Double = 0          // bytes
    var total: Double = 0
    var appMemory: Double = 0
    var wired: Double = 0
    var compressed: Double = 0
    var swap: Double = 0
    var pressure: Int = 1         // 1 normal, 2 warning, 4 critical
}

enum MemorySampler {
    static func sample() -> MemoryReading {
        var r = MemoryReading()
        r.total = Double(ProcessInfo.processInfo.physicalMemory)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let ok = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        if ok == KERN_SUCCESS {
            let page = Double(vm_kernel_page_size)
            r.appMemory = Double(Int64(stats.internal_page_count) - Int64(stats.purgeable_count)) * page
            r.wired = Double(stats.wire_count) * page
            r.compressed = Double(stats.compressor_page_count) * page
            r.used = r.appMemory + r.wired + r.compressed
        }
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 { r.pressure = Int(level) }
        var swap = xsw_usage()
        size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 { r.swap = Double(swap.xsu_used) }
        return r
    }
}

// MARK: - Disk

final class DiskSampler {
    private var lastBytes: (read: UInt64, write: UInt64)?
    private var lastTime: TimeInterval = 0

    static func space() -> (free: Double, total: Double)? {
        let u = URL(fileURLWithPath: "/")
        guard let v = try? u.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
              let free = v.volumeAvailableCapacityForImportantUsage, let total = v.volumeTotalCapacity else { return nil }
        return (Double(free), Double(total))
    }

    /// Bytes per second read and written by all disks.
    func throughput() -> (read: Double, write: Double)? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var read: UInt64 = 0, write: UInt64 = 0
        while case let s = IOIteratorNext(it), s != 0 {
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let d = props?.takeRetainedValue() as? [String: Any],
               let st = d["Statistics"] as? [String: Any] {
                read &+= (st["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
                write &+= (st["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            }
            IOObjectRelease(s)
        }
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastBytes = (read, write); lastTime = now }
        guard let last = lastBytes, now > lastTime, read >= last.read, write >= last.write else { return nil }
        let dt = now - lastTime
        return (Double(read - last.read) / dt, Double(write - last.write) / dt)
    }
}

// MARK: - GPU

struct GPUReading {
    var utilization: Double?      // 0...1
    var memory: Double?           // bytes in use
    var apps: [(name: String, share: Double)] = []
}

final class GPUSampler {
    private var lastTimes: [String: UInt64] = [:]
    private var lastClock: TimeInterval = 0

    func sample() -> GPUReading {
        var r = GPUReading()
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return r }
        defer { IOObjectRelease(it) }
        var times: [String: UInt64] = [:]
        while case let s = IOIteratorNext(it), s != 0 {
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(s, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let d = props?.takeRetainedValue() as? [String: Any],
               let perf = d["PerformanceStatistics"] as? [String: Any] {
                if let u = (perf["Device Utilization %"] as? NSNumber)?.doubleValue { r.utilization = max(r.utilization ?? 0, u / 100) }
                if let m = (perf["In use system memory"] as? NSNumber)?.doubleValue { r.memory = (r.memory ?? 0) + m }
            }
            // Each app using the GPU has a client below the accelerator, with its accumulated GPU time.
            var children: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(s, kIOServicePlane, &children) == KERN_SUCCESS {
                while case let c = IOIteratorNext(children), c != 0 {
                    var cp: Unmanaged<CFMutableDictionary>?
                    if IORegistryEntryCreateCFProperties(c, &cp, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                       let cd = cp?.takeRetainedValue() as? [String: Any],
                       let creator = cd["IOUserClientCreator"] as? String,
                       let usage = cd["AppUsage"] as? [[String: Any]] {
                        let t = usage.compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.uint64Value }.reduce(0, &+)
                        let name = GPUSampler.appName(creator)
                        times[name, default: 0] &+= t
                    }
                    IOObjectRelease(c)
                }
                IOObjectRelease(children)
            }
            IOObjectRelease(s)
        }
        let now = ProcessInfo.processInfo.systemUptime
        if lastClock > 0, now > lastClock {
            let dt = (now - lastClock) * 1e9
            var apps: [(String, Double)] = []
            for (name, t) in times {
                if let old = lastTimes[name], t > old { apps.append((name, Double(t - old) / dt)) }
            }
            r.apps = apps.filter { $0.1 > 0.005 }.sorted { $0.1 > $1.1 }.prefix(3).map { (name: $0.0, share: min($0.1, 1)) }
        }
        lastTimes = times
        lastClock = now
        return r
    }

    /// "pid 123, WindowServer" → a readable app name.
    static func appName(_ creator: String) -> String {
        let parts = creator.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        if let p = parts.first, p.hasPrefix("pid "), let pid = Int32(p.dropFirst(4)),
           let app = NSRunningApplication(processIdentifier: pid)?.localizedName {
            return app
        }
        let raw = parts.count > 1 ? parts[1] : creator
        return Processes.friendly(raw)
    }
}

// MARK: - Processes

struct ProcessUse {
    var name: String
    var cpu: Double = 0          // share of the whole CPU (0...1)
    var memory: Double = 0       // bytes
    var diskWrite: Double = 0    // bytes per second
}

final class Processes {
    private var last: [pid_t: (cpu: UInt64, write: UInt64)] = [:]
    private var lastClock: TimeInterval = 0
    private let timebase: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb.denom == 0 ? 1 : Double(tb.numer) / Double(tb.denom)
    }()
    private let cores = Double(ProcessInfo.processInfo.activeProcessorCount)

    static func friendly(_ name: String) -> String {
        switch name {
        case "WindowServer": return "Affichage des écrans"
        case "kernel_task": return "Système (noyau)"
        case "mds_stores", "mds", "mdworker_shared": return "Spotlight (indexation)"
        case "backupd": return "Time Machine"
        case "com.apple.WebKit.WebContent": return "Pages web"
        case "ffmpeg": return "ffmpeg (encodage)"
        case "yt-dlp": return "yt-dlp (téléchargement)"
        default: return name
        }
    }

    private var names: [pid_t: String] = [:]

    private func name(of pid: pid_t) -> String {
        if let n = names[pid] { return n }
        let n = lookupName(pid)
        names[pid] = n
        return n
    }

    private func lookupName(_ pid: pid_t) -> String {
        if let app = NSRunningApplication(processIdentifier: pid), let n = app.localizedName { return n }
        var buf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buf, UInt32(buf.count))
        let n = String(cString: buf)
        return Processes.friendly(n.isEmpty ? "pid \(pid)" : n)
    }

    /// Groups processes by name and returns the biggest users of CPU, memory and disk.
    func sample() -> [ProcessUse] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard got > 0 else { return [] }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = lastClock > 0 ? now - lastClock : 0
        var current: [pid_t: (cpu: UInt64, write: UInt64)] = [:]
        var byName: [String: ProcessUse] = [:]
        for pid in pids.prefix(Int(got)) where pid > 0 {
            var ru = rusage_info_v2()
            let ok = withUnsafeMutablePointer(to: &ru) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
            }
            guard ok == 0 else { continue }
            let cpu = ru.ri_user_time &+ ru.ri_system_time
            current[pid] = (cpu, ru.ri_diskio_byteswritten)
            let nm = name(of: pid)
            var use = byName[nm] ?? ProcessUse(name: nm)
            use.memory += Double(ru.ri_phys_footprint)
            if dt > 0, let old = last[pid] {
                if cpu >= old.cpu { use.cpu += Double(cpu - old.cpu) * timebase / 1e9 / dt / cores }
                if ru.ri_diskio_byteswritten >= old.write { use.diskWrite += Double(ru.ri_diskio_byteswritten - old.write) / dt }
            }
            byName[nm] = use
        }
        last = current
        lastClock = now
        names = names.filter { current[$0.key] != nil }
        return Array(byName.values)
    }
}

// MARK: - Network

struct LinkInfo {
    var interface: String?        // "en0"
    var kind: String = "Réseau"   // "Ethernet", "Wi-Fi"
    var speed: Double?            // bits per second
    var router: String?
}

final class NetworkSampler {
    private var last: (rx: UInt64, tx: UInt64, time: TimeInterval)?
    private var lastIface: String?
    private(set) var link = LinkInfo()
    private var linkChecked: TimeInterval = 0

    private func refreshLink() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - linkChecked > 10 || link.interface == nil else { return }
        linkChecked = now
        var l = LinkInfo()
        if let store = SCDynamicStoreCreate(nil, "822.STAT" as CFString, nil, nil),
           let d = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any] {
            l.interface = d["PrimaryInterface"] as? String
            l.router = d["Router"] as? String
        }
        if let iface = l.interface, let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for i in all where (SCNetworkInterfaceGetBSDName(i) as String?) == iface {
                let t = SCNetworkInterfaceGetInterfaceType(i) as String? ?? ""
                l.kind = t == (kSCNetworkInterfaceTypeIEEE80211 as String) ? "Wi-Fi" : "Ethernet"
            }
        }
        l.speed = link.speed
        link = l
    }

    /// Bytes per second received and sent on the main connection.
    func sample() -> (rx: Double, tx: Double, totalRx: UInt64)? {
        refreshLink()
        guard let iface = link.interface else { return nil }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return nil }
        var rx: UInt64 = 0, tx: UInt64 = 0, found = false
        buf.withUnsafeBytes { raw in
            var off = 0
            while off + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr.self)
                if Int32(hdr.ifm_type) == RTM_IFINFO2, off + MemoryLayout<if_msghdr2>.size <= len {
                    let h2 = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
                    if if_indextoname(UInt32(h2.ifm_index), &name) != nil, String(cString: name) == iface {
                        rx = h2.ifm_data.ifi_ibytes
                        tx = h2.ifm_data.ifi_obytes
                        if h2.ifm_data.ifi_baudrate > 0 { link.speed = Double(h2.ifm_data.ifi_baudrate) }
                        found = true
                    }
                }
                if hdr.ifm_msglen == 0 { break }
                off += Int(hdr.ifm_msglen)
            }
        }
        guard found else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        defer { last = (rx, tx, now); lastIface = iface }
        guard let l = last, lastIface == iface, now > l.time, rx >= l.rx, tx >= l.tx else { return (0, 0, rx) }
        let dt = now - l.time
        return (Double(rx - l.rx) / dt, Double(tx - l.tx) / dt, rx)
    }
}
