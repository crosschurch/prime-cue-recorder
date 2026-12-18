import XCTest
@testable import CueListen

final class YouTubeTests: XCTestCase {
    func testVideoIdsFromLinks() {
        for link in ["https://www.youtube.com/watch?v=abcDEF12_-3&list=RDx&start_radio=1", "https://youtu.be/abcDEF12_-3?t=5",
                     "https://m.youtube.com/shorts/abcDEF12_-3", "https://music.youtube.com/watch?v=abcDEF12_-3"] {
            XCTAssertEqual(YouTube.videoId(link), "abcDEF12_-3", link)
        }
        for other in ["goodness of god", "https://example.com/watch?v=abcDEF12_-3", "https://youtube.com.example.com/watch?v=abcDEF12_-3",
                      "https://www.youtube.com/watch?v=--exec"] {
            XCTAssertNil(YouTube.videoId(other), other)
        }
    }

    /// LISTEN_ONLINE="search words": searches and downloads for real. LISTEN_FRESH=1 uses a fresh yt-dlp.
    func testOnline() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let query = env["LISTEN_ONLINE"] else { throw XCTSkip("LISTEN_ONLINE not set") }
        if env["LISTEN_FRESH"] != nil { _ = try await YouTube.installTool() }
        print("TOOL", YouTube.tool?.path ?? "none")
        let begun = Date()
        let videos = try await YouTube.search(query)
        for v in videos { print("VIDEO", v.id, v.duration ?? 0, v.title, "|", v.channel) }
        print("SEARCH took", Date().timeIntervalSince(begun))
        let file = try await YouTube.audio(of: try XCTUnwrap(videos.first))
        let sound = try await Audio.load(file)
        print("AUDIO", file.lastPathComponent, Double(sound.count) / 16000, "s; took", Date().timeIntervalSince(begun))
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    /// LISTEN_GET_MODEL=1 downloads the 574 MB speech model the way a new user's copy does, then deletes it.
    func testModelDownload() async throws {
        guard ProcessInfo.processInfo.environment["LISTEN_GET_MODEL"] != nil else { throw XCTSkip("LISTEN_GET_MODEL not set") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(SpeechModel.name)
        let begun = Date()
        let seen = Seen()
        try await Storage.download(SpeechModel.source, to: file, sha256: SpeechModel.checksum) { seen.add($0) }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int, SpeechModel.bytes)
        XCTAssertGreaterThan(seen.values.filter { $0 > 0 && $0 < 1 }.count, 5, "progress should move")
        print("MODEL took", Date().timeIntervalSince(begun), "updates", seen.values.count)
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [Double] = []
        func add(_ x: Double) { lock.withLock { all.append(x) } }
        var values: [Double] { lock.withLock { all } }
    }
}
