import Darwin
import Foundation
import IOKit.ps

enum SystemMetricService {
    static func memoryUsedPercent() -> Double? {
        var statistics = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &statistics) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pageSize = Double(vm_kernel_page_size)
        let usedPages = Double(
            statistics.active_count
                + statistics.inactive_count
                + statistics.wire_count
                + statistics.compressor_page_count
        )
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard total > 0 else { return nil }
        return min(100, max(0, usedPages * pageSize / total * 100))
    }

    static func networkBytes() -> UInt64? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        var total: UInt64 = 0
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = current {
            let flags = Int32(interface.pointee.ifa_flags)
            if flags & IFF_UP != 0,
               flags & IFF_LOOPBACK == 0,
               interface.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
               let data = interface.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                total += UInt64(data.pointee.ifi_ibytes) + UInt64(data.pointee.ifi_obytes)
            }
            current = interface.pointee.ifa_next
        }
        return total
    }

    static func batteryDischargeWatts() -> Double? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                  let current = description[kIOPSCurrentKey] as? NSNumber,
                  let voltage = description[kIOPSVoltageKey] as? NSNumber,
                  let charging = description[kIOPSIsChargingKey] as? Bool,
                  !charging else { continue }
            let watts = abs(current.doubleValue) * voltage.doubleValue / 1_000_000
            if watts.isFinite, watts >= 0 { return watts }
        }
        return nil
    }
}
