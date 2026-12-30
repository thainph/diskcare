import Foundation
import Testing
@testable import DiskCareCore

@Suite struct CommandOutputTests {
    @Test func latestLineSkipsBlankLinesAndTreatsCarriageReturnAsABreak() {
        #expect(CommandOutputBuffer.latestLine(in: Data("first\nsecond\n\n  \n".utf8)) == "second")
        #expect(CommandOutputBuffer.latestLine(in: Data("Downloading 10%\rDownloading 55%\r".utf8)) == "Downloading 55%")
        #expect(CommandOutputBuffer.latestLine(in: Data("\n\n".utf8)) == nil)
    }

    @Test func bufferKeepsOnlyTheTail() {
        let buffer = CommandOutputBuffer(onLine: nil)
        buffer.append(Data(repeating: UInt8(ascii: "a"), count: CommandOutputBuffer.limit))
        buffer.append(Data("\nlast line".utf8))
        #expect(buffer.text.hasSuffix("last line"))
        #expect(buffer.text.utf8.count <= CommandOutputBuffer.limit)
    }

    @Test func executeStreamsLinesAndReturnsTheFullOutput() {
        let lines = Lines()
        let result = ProcessRunner.execute("/bin/sh", ["-c", "echo one; sleep 0.2; echo two >&2; sleep 0.2; echo three; exit 3"], timeout: 10) { line in
            lines.add(line)
        }
        #expect(result?.status == 3)
        #expect(result?.output == "one\ntwo\nthree")
        #expect(!lines.values.isEmpty)
        #expect(lines.values.allSatisfy { ["one", "two", "three"].contains($0) })
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ line: String) { lock.withLock { storage.append(line) } }
    var values: [String] { lock.withLock { storage } }
}
