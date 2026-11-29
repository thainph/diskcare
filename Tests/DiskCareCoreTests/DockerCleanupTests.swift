import Foundation
import Synchronization
import Testing
@testable import DiskCareCore

/// Records requests and answers them from a handler keyed by "METHOD /path".
final class FakeDockerTransport: DockerTransport {
    typealias Handler = @Sendable (DockerRequest) -> (Int, String)?
    private let log = Mutex<[DockerRequest]>([])
    private let handler: Handler

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [DockerRequest] { log.withLock { $0 } }
    var calls: [String] { requests.map { "\($0.method.rawValue) \($0.path)" } }

    func send(_ request: DockerRequest) throws -> HTTPResponse {
        log.withLock { $0.append(request) }
        let (status, body) = handler(request) ?? (404, #"{"message":"not found"}"#)
        return HTTPResponse(statusCode: status, reason: "", headers: [:], body: Data(body.utf8))
    }
}

@Suite struct DockerRequestTests {
    @Test func encodesPathAndQuery() {
        let filters = DockerRequest.filters(["volume": ["shop_pgdata"]])
        #expect(filters == #"{"volume":["shop_pgdata"]}"#)
        let request = DockerRequest(.get, "/containers/json", query: [("all", "1"), ("filters", filters)])
        #expect(request.target == "/containers/json?all=1&filters=%7B%22volume%22%3A%5B%22shop_pgdata%22%5D%7D")

        #expect(DockerRequest(.post, "/build/prune", query: [("all", "true")]).target == "/build/prune?all=true")
        // Image references keep slashes and colons in the path.
        #expect(DockerRequest(.delete, "/images/ghcr.io/org/app:1.0").target == "/images/ghcr.io/org/app:1.0")
        #expect(DockerRequest(.delete, "/volumes/a b").target == "/volumes/a%20b")
        #expect(DockerRequest(.get, "/x", query: [("q", "a&b=c+d")]).target == "/x?q=a%26b%3Dc%2Bd")
    }

    @Test func buildsRequestHead() {
        let post = String(decoding: UnixSocketHTTPClient.requestHead(method: "POST", target: "/build/prune?all=true", body: nil, contentType: "application/json", host: "localhost"), as: UTF8.self)
        #expect(post.hasPrefix("POST /build/prune?all=true HTTP/1.1\r\n"))
        #expect(post.contains("Content-Length: 0\r\n"))
        #expect(post.hasSuffix("\r\n\r\n"))

        let body = Data(#"{"Name":"v"}"#.utf8)
        let create = String(decoding: UnixSocketHTTPClient.requestHead(method: "POST", target: "/volumes/create", body: body, contentType: "application/json", host: "localhost"), as: UTF8.self)
        #expect(create.contains("Content-Type: application/json\r\nContent-Length: \(body.count)\r\n"))

        let get = String(decoding: UnixSocketHTTPClient.requestHead(method: "GET", target: "/_ping", body: nil, contentType: "application/json", host: "localhost"), as: UTF8.self)
        #expect(!get.contains("Content-Length"))
    }

    @Test func splitsImageReferences() {
        #expect(DockerVolumeBackup.splitReference("alpine:latest") == ("alpine", "latest"))
        #expect(DockerVolumeBackup.splitReference("busybox") == ("busybox", "latest"))
        #expect(DockerVolumeBackup.splitReference("registry:5000/tools/alpine") == ("registry:5000/tools/alpine", "latest"))
    }

    @Test func demultiplexesLogs() {
        var data = Data([2, 0, 0, 0, 0, 0, 0, 5])
        data.append(Data("oops\n".utf8))
        data.append(Data([1, 0, 0, 0, 0, 0, 0, 2]))
        data.append(Data("ok".utf8))
        #expect(DockerVolumeBackup.demultiplex(data) == "oops\nok")
        #expect(DockerVolumeBackup.demultiplex(Data("plain".utf8)) == "plain")
    }

    @Test func validatesVolumeNames() {
        #expect(throws: Never.self) { try DockerVolumeBackup.validate("shop_pgdata-1.2") }
        #expect(throws: DockerBackupError.self) { try DockerVolumeBackup.validate("../etc") }
        #expect(throws: DockerBackupError.self) { try DockerVolumeBackup.validate("") }
        #expect(throws: DockerBackupError.self) { try DockerVolumeBackup.validate("a/b") }
    }
}

@Suite struct DockerCleanupPlannerTests {
    private func report() throws -> DockerReport {
        let df = try JSONDecoder().decode(SystemDFResponse.self, from: Data(DockerReportTests.legacyFixture.utf8))
        return DockerReport(systemDF: df, version: nil, socketPath: "/tmp/d.sock")
    }

    @Test func emptySelectionPlansNothing() throws {
        #expect(DockerCleanupPlanner.plan(try report(), selection: DockerCleanupSelection()).isEmpty)
    }

    @Test func plansImagesCacheAndContainersInOrder() throws {
        let plan = DockerCleanupPlanner.plan(try report(), selection: DockerCleanupSelection(images: true, buildCache: true, containers: true))
        #expect(plan.items.map(\.action) == [.removeContainer, .removeImage, .removeImage, .pruneBuildCache])
        #expect(plan.items[0].target == "c2")
        // Only unused images; the in-use app:latest is never planned.
        #expect(plan.items.filter { $0.action == .removeImage }.map(\.target) == ["sha256:bbbbbbbbbbbbbbbb", "sha256:cccccccccccccccc"])
        #expect(plan.items[1].estimatedBytes == 400)
        #expect(plan.items[3].estimatedBytes == 3_000)
    }

    @Test func plansVolumesForDirectDeletion() throws {
        let hex = String(repeating: "0f", count: 32)
        let selection = DockerCleanupSelection(volumes: ["loose", "live", "missing"], projects: ["shop", "ghost"], anonymousVolumes: true)
        let plan = DockerCleanupPlanner.plan(try report(), selection: selection)
        #expect(plan.items.map(\.target) == ["loose", "shop_pgdata", hex])
        #expect(plan.items.map(\.isAnonymousVolume) == [false, false, true])
        // In-use and unknown volumes are reported, never planned.
        #expect(plan.skipped.keys.sorted() == ["live", "missing", "project ghost"])
        // Named volumes are deleted directly: the plan frees their full size.
        #expect(plan.items.allSatisfy { $0.action == .removeVolume })
        #expect(plan.estimatedBytes == plan.items.reduce(0) { $0 + ($1.estimatedBytes ?? 0) })
    }

    @Test func duplicatesAreCollapsed() throws {
        let plan = DockerCleanupPlanner.plan(try report(), selection: DockerCleanupSelection(volumes: ["shop_pgdata"], projects: ["shop"]))
        #expect(plan.items.map(\.target) == ["shop_pgdata"])
    }

    @Test func unavailableReportPlansNothing() {
        let plan = DockerCleanupPlanner.plan(.unavailable(socketPath: nil, error: "down"), selection: DockerCleanupSelection(images: true))
        #expect(plan.isEmpty)
    }
}

@Suite struct DockerCleanerTests {
    private func volumeItem(_ name: String = "shop_pgdata") -> DockerCleanupItem {
        DockerCleanupItem(action: .removeVolume, target: name, label: name, estimatedBytes: 1_000)
    }

    /// A daemon with one volume, used by `volumeUsers`.
    private func daemon(volumeUsers: String = "[]") -> FakeDockerTransport {
        FakeDockerTransport { request in
            switch (request.method, request.path) {
            case (.get, "/volumes/shop_pgdata"): (200, #"{"Name":"shop_pgdata","Driver":"local","Labels":{"com.docker.compose.project":"shop"}}"#)
            case (.get, "/containers/json"): (200, volumeUsers)
            case (.delete, "/volumes/shop_pgdata"): (204, "")
            default: nil
            }
        }
    }

    @Test func volumeIsDeletedDirectly() throws {
        let transport = daemon()
        let outcome = DockerCleaner(transport: transport).execute(volumeItem())
        #expect(outcome.succeeded, "\(outcome.error ?? "")")
        #expect(outcome.reclaimedBytes == 1_000)
        // No helper container, no archive: usage is re-checked, then the volume is deleted without force.
        #expect(!transport.calls.contains("POST /containers/create"))
        #expect(transport.calls == ["GET /volumes/shop_pgdata", "GET /containers/json", "DELETE /volumes/shop_pgdata"])
        #expect(transport.requests.last?.target == "/volumes/shop_pgdata?force=false")
    }

    @Test func goneVolumeIsSkipped() {
        let transport = daemon()
        let outcome = DockerCleaner(transport: transport).execute(volumeItem("ghost"))
        #expect(!outcome.succeeded)
        #expect(!transport.calls.contains { $0.hasPrefix("DELETE") })
    }

    @Test func volumeInUseIsSkipped() {
        let transport = daemon(volumeUsers: #"[{"Id":"abc","Names":["/shop-db-1"]}]"#)
        let outcome = DockerCleaner(transport: transport).execute(volumeItem())
        #expect(!outcome.succeeded)
        #expect(outcome.error?.contains("shop-db-1") == true)
        #expect(!transport.calls.contains { $0.hasPrefix("DELETE") })
    }

    @Test func runningContainerIsNotRemoved() {
        let transport = FakeDockerTransport { request in
            request.path == "/containers/c2/json" ? (200, #"{"Id":"c2","State":{"Status":"running","Running":true}}"#) : nil
        }
        let item = DockerCleanupItem(action: .removeContainer, target: "c2", label: "db", estimatedBytes: 50)
        let outcome = DockerCleaner(transport: transport).execute(item)
        #expect(!outcome.succeeded)
        #expect(transport.calls == ["GET /containers/c2/json"])
    }

    @Test func stoppedContainerIsRemovedWithoutForce() throws {
        let transport = FakeDockerTransport { request in
            switch (request.method, request.path) {
            case (.get, "/containers/c2/json"): (200, #"{"Id":"c2","State":{"Status":"exited","Running":false}}"#)
            case (.delete, "/containers/c2"): (204, "")
            default: nil
            }
        }
        let item = DockerCleanupItem(action: .removeContainer, target: "c2", label: "db", estimatedBytes: 50)
        #expect(DockerCleaner(transport: transport).execute(item).succeeded)
        #expect(transport.requests.last?.target == "/containers/c2?v=false&force=false")
    }

    @Test func multiTagImageIsUntaggedThenGone() {
        let untagged = Mutex(0)
        let transport = FakeDockerTransport { request in
            switch (request.method, request.path) {
            case (.get, "/images/sha256:bbb/json"):
                // Docker drops the image once its last tag is removed.
                return untagged.withLock { $0 } < 2 ? (200, #"{"Id":"sha256:bbb"}"#) : nil
            case (.get, "/containers/json"): return (200, "[]")
            case (.delete, "/images/old:1"), (.delete, "/images/old:2"):
                untagged.withLock { $0 += 1 }
                return (200, "[]")
            default: return nil
            }
        }
        let item = DockerCleanupItem(action: .removeImage, target: "sha256:bbb", label: "old", estimatedBytes: 400, tags: ["old:1", "old:2"])
        let outcome = DockerCleaner(transport: transport).execute(item)
        #expect(outcome.succeeded, "\(outcome.error ?? "")")
        #expect(transport.calls.filter { $0.hasPrefix("DELETE") } == ["DELETE /images/old:1", "DELETE /images/old:2"])
        let usage = transport.requests.first { $0.path == "/containers/json" }
        #expect(usage?.target == "/containers/json?all=1&filters=%7B%22ancestor%22%3A%5B%22sha256%3Abbb%22%5D%7D")
    }

    @Test func singleTagImageIsDeletedByID() {
        let transport = FakeDockerTransport { request in
            switch (request.method, request.path) {
            case (.get, "/images/sha256:bbb/json"): (200, #"{"Id":"sha256:bbb"}"#)
            case (.get, "/containers/json"): (200, "[]")
            case (.delete, "/images/sha256:bbb"): (200, "[]")
            default: nil
            }
        }
        let item = DockerCleanupItem(action: .removeImage, target: "sha256:bbb", label: "old", estimatedBytes: 400, tags: ["old:1"])
        #expect(DockerCleaner(transport: transport).execute(item).succeeded)
        #expect(transport.requests.last?.target == "/images/sha256:bbb?force=false&noprune=false")
    }

    @Test func imageInUseIsSkipped() {
        let transport = FakeDockerTransport { request in
            switch request.path {
            case "/images/sha256:bbb/json": (200, #"{"Id":"sha256:bbb"}"#)
            case "/containers/json": (200, #"[{"Id":"x","Names":["/web"]}]"#)
            default: nil
            }
        }
        let item = DockerCleanupItem(action: .removeImage, target: "sha256:bbb", label: "old", estimatedBytes: 400, tags: ["old:1"])
        let outcome = DockerCleaner(transport: transport).execute(item)
        #expect(!outcome.succeeded)
        #expect(!transport.calls.contains { $0.hasPrefix("DELETE") })
    }

    @Test func buildCachePruneReportsApiBytes() {
        let transport = FakeDockerTransport { request in
            request.target == "/build/prune?all=true" ? (200, #"{"CachesDeleted":["a","b"],"SpaceReclaimed":12345}"#) : nil
        }
        let item = DockerCleanupItem(action: .pruneBuildCache, target: DockerCleanupPlanner.buildCacheTarget, label: "cache", estimatedBytes: 999)
        let outcome = DockerCleaner(transport: transport).execute(item)
        #expect(outcome.succeeded)
        #expect(outcome.reclaimedBytes == 12_345)
        #expect(!outcome.reclaimedIsEstimate)
    }

    @Test func pullsHelperImageWhenMissing() throws {
        let transport = FakeDockerTransport { request in
            request.target == "/images/create?fromImage=alpine&tag=latest"
                ? (200, "{\"status\":\"Pulling\"}\n{\"error\":\"manifest unknown\"}\n") : nil
        }
        let backup = DockerVolumeBackup(transport: transport, directory: URL(fileURLWithPath: NSTemporaryDirectory()))
        #expect(throws: DockerBackupError.self) { try backup.ensureHelperImage() }
        #expect(transport.calls == ["GET /images/alpine:latest/json", "POST /images/create"])
    }
}
