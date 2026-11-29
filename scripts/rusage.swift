// Prints one JSON line of resource counters for each given pid (same user, no sudo needed).
// Used by scripts/measure-resources.sh; compile with `swiftc -O scripts/rusage.swift -o rusage`.
//
//   rusage <pid>...
//
// Times are nanoseconds, sizes bytes. Wakeups, CPU time and energy are cumulative since launch:
// callers take deltas between two samples.
import Darwin
import Foundation

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func nanoseconds(_ ticks: UInt64) -> UInt64 { ticks * UInt64(timebase.numer) / UInt64(timebase.denom) }

for argument in CommandLine.arguments.dropFirst() {
    guard let pid = Int32(argument) else { continue }
    var info = rusage_info_v6()
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
    }
    guard status == 0 else {
        print(#"{"pid":\#(pid),"error":"proc_pid_rusage failed (\#(errno))"}"#)
        continue
    }
    var task = proc_taskinfo()
    let size = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, Int32(MemoryLayout<proc_taskinfo>.size))
    let threads = size == Int32(MemoryLayout<proc_taskinfo>.size) ? Int(task.pti_threadnum) : -1
    let fields: [(String, UInt64)] = [
        ("footprint", info.ri_phys_footprint),
        ("footprint_peak", info.ri_lifetime_max_phys_footprint),
        ("rss", info.ri_resident_size),
        ("user_ns", nanoseconds(info.ri_user_time)),
        ("system_ns", nanoseconds(info.ri_system_time)),
        ("idle_wakeups", info.ri_pkg_idle_wkups),
        ("interrupt_wakeups", info.ri_interrupt_wkups),
        ("energy_nj", info.ri_energy_nj),
        ("billed_energy", info.ri_billed_energy),
        ("disk_read", info.ri_diskio_bytesread),
        ("disk_written", info.ri_diskio_byteswritten),
    ]
    let body = fields.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",")
    print("{\"pid\":\(pid),\"threads\":\(threads),\(body)}")
}
