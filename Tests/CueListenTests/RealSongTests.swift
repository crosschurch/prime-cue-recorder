import CueCore
import XCTest
@testable import CueListen

/// Times a real song, when pointed at one. Nothing in Prime is changed.
/// LISTEN_SHOTS=a.png:b.png LISTEN_REF=song.m4a LISTEN_VERSION=<Prime version id> LISTEN_MODEL=ggml….bin
/// and LISTEN_EXPECT=cues.json ([{"slide": 1, "beat": 13}]) to compare.
final class RealSongTests: XCTestCase {
    func testRealSong() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let shots = env["LISTEN_SHOTS"] else { throw XCTSkip("LISTEN_SHOTS not set") }
        let slides = try await SlideScreenshots.read(shots.split(separator: ":").map { URL(fileURLWithPath: String($0)) })
        for s in slides { print("SLIDE \(s.number) [\(s.group)] \(s.text.replacingOccurrences(of: "\n", with: " / "))") }
        XCTAssertEqual(SlideScreenshots.missing(in: slides), [])
        guard let ref = env["LISTEN_REF"], let version = env["LISTEN_VERSION"], let model = env["LISTEN_MODEL"] else { return }

        let db = try PrimeDB.locate()
        let song = try db.song(versionId: version)
        let stems = try db.stems(versionId: version)
        let begun = Date()
        let heard = try await Listener.words(in: URL(fileURLWithPath: ref), stems: stems.instruments, vocals: stems.vocals,
                                             model: URL(fileURLWithPath: model)) { step in
            print(String(format: "STEP %.1fs", Date().timeIntervalSince(begun)), step)
        }
        let placed = SungTiming.place(slides, heard: SungTiming.arranged(heard, song: song))
        var start = 0.0
        let sections = song.arrangement.map { s -> (type: String, start: Double) in
            defer { start += s.beats * 60 / song.tempo }
            return (s.type, start)
        }
        let clicks = SungTiming.clicks(placed, duration: start, lead: 1.5, sections: sections)
        let plan = CueEngine.planExact(clicks: clicks, song: song, leadSeconds: 1.5)
        var expected: [Int: Double] = [:]
        if let path = env["LISTEN_EXPECT"],
           let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[String: Any]] {
            for r in rows { expected[r["slide"] as! Int] = (r["beat"] as! NSNumber).doubleValue }
        }
        let origin = song.sections[0].startBeat
        for cue in plan.cues {
            let click = clicks[cue.click]
            let off = expected[cue.slide].map { (cue.beat + origin - $0) * 60 / song.tempo }
            print(String(format: "CUE %2d beat %6.1f lead %@ vs expected %@ heard %.0f%% %@", cue.slide, cue.beat + origin,
                         click.sung.map { String(format: "%.1f", $0 - cue.time!) } ?? "  -",
                         off.map { String(format: "%+.1fs", $0) } ?? "-",
                         (placed.first { $0.slide.number == cue.slide }?.heard ?? 0) * 100, click.note ?? ""))
        }
        for w in plan.warnings { print("WARN", w) }
    }
}
