import Darwin
import Foundation

/// Bounded waiting on helper processes (git, chmod, tool commands): nothing DiskCare spawns may hang a scan
/// or a cleanup, whether the child stalls on a hung filesystem, ignores SIGTERM, or a grandchild keeps its
/// output pipe open after it exits.
enum Subprocess {
    struct Collected {
        var output = Data()
        var timedOut = false
        var tooLarge = false
    }

    /// Reads `pipe` until EOF, `timeout` or `maxBytes`, then stops (if needed) and reaps `process`.
    /// The read polls with the deadline, so an open pipe alone can never block past it.
    static func collect(
        _ process: Process, pipe: Pipe?, timeout: TimeInterval, maxBytes: Int = .max, grace: TimeInterval = 3
    ) -> Collected {
        var result = Collected()
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeout) * 1e9)
        func remainingMilliseconds() -> Int32 {
            let now = DispatchTime.now().uptimeNanoseconds
            return now >= deadline ? 0 : Int32(min(1_000, (deadline - now) / 1_000_000 + 1))
        }
        if let pipe {
            let descriptor = pipe.fileHandleForReading.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            reading: while true {
                let wait = remainingMilliseconds()
                guard wait > 0 else {
                    result.timedOut = true
                    break
                }
                var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&poller, 1, wait)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                // Child gone but the pipe still open: a grandchild holds it. What the child wrote was already read.
                if ready == 0 { if process.isRunning { continue } else { break } }
                let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                switch count {
                case 0:
                    break reading
                case ..<0:
                    if errno == EINTR || errno == EAGAIN { continue }
                    break reading
                default:
                    result.output.append(contentsOf: buffer[0..<count])
                    if result.output.count > maxBytes {
                        result.tooLarge = true
                        break reading
                    }
                }
            }
        } else {
            while process.isRunning {
                guard remainingMilliseconds() > 0 else {
                    result.timedOut = true
                    break
                }
                usleep(20_000)
            }
        }
        if result.timedOut || result.tooLarge {
            stop(process, grace: grace)
        } else {
            // EOF: the child closed its output, but a grandchild may have kept it open and the child may still run.
            while process.isRunning {
                guard remainingMilliseconds() > 0 else {
                    result.timedOut = true
                    stop(process, grace: grace)
                    break
                }
                usleep(5_000)
            }
        }
        process.waitUntilExit()
        if result.timedOut {
            let name = process.executableURL?.lastPathComponent ?? "process"
            DiskCareLog.process.error("\(name, privacy: .public) timed out after \(timeout, format: .fixed(precision: 0)) s and was stopped")
        }
        return result
    }

    /// SIGTERM, then SIGKILL if the process is still running after `grace`.
    static func stop(_ process: Process, grace: TimeInterval = 3) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(grace)
        while process.isRunning, Date() < deadline { usleep(10_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}
