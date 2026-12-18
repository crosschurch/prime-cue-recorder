import AppKit
import CueCore
import XCTest
@testable import CueListen

final class CueListenTests: XCTestCase {
    /// A picture like ProPresenter's slide grid.
    func grid(_ slides: [(label: String, text: String)], first: Int = 1, columns: Int = 4, rows: Int = 3) -> CGImage {
        let cell = CGSize(width: 260, height: 168)
        let size = CGSize(width: cell.width * CGFloat(columns) + 10, height: cell.height * CGFloat(rows) + 20)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(white: 0.12, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        func draw(_ s: String, _ x: CGFloat, _ y: CGFloat, _ font: CGFloat) {
            s.draw(at: NSPoint(x: x, y: size.height - y - font * 1.2),
                   withAttributes: [.font: NSFont.boldSystemFont(ofSize: font), .foregroundColor: NSColor.white])
        }
        for (i, s) in slides.enumerated() {
            let x = 5 + CGFloat(i % columns) * cell.width, y = 8 + CGFloat(i / columns) * cell.height
            NSColor(white: 0.04, alpha: 1).setFill()
            NSRect(x: x, y: size.height - y - 140, width: 250, height: 140).fill()
            NSColor(red: 0.75, green: 0.1, blue: 0.25, alpha: 1).setFill()
            NSRect(x: x, y: size.height - y - 157, width: 250, height: 17).fill()
            draw("\(first + i)" + (s.label.isEmpty ? "" : " " + s.label), x + 3, y + 141, 11)
            for (k, line) in s.text.split(separator: "\n").enumerated() { draw(String(line), x + 40, y + 35 + CGFloat(k) * 18, 14) }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage!
    }

    func testReadsSlidesFromOverlappingScreenshots() async throws {
        let one = grid([("Intro", ""), ("Verse 1", "Morning over\nmountain water"), ("", "Silver river\nrunning slow"), ("Chorus", "Lift the lantern"),
                        ("", "Carry every ember"), ("Vamp", ""), ("Verse 2", "Evening under cedar"), ("", "Golden window")])
        let two = grid([("", "Carry every ember"), ("Vamp", ""), ("Verse 2", "Evening under cedar"), ("", "Golden window"), ("Ending", "")], first: 5)
        let slides = try await SlideScreenshots.read(images: [one, two])
        XCTAssertEqual(slides.map(\.number), Array(1...9))
        XCTAssertEqual(slides.map(\.isBlank), [true, false, false, false, false, true, false, false, true])
        XCTAssertEqual(SungTiming.words(slides[1].text), ["morning", "over", "mountain", "water"])
        XCTAssertEqual(slides.map(\.group), ["Intro", "Verse 1", "Verse 1", "Chorus", "Chorus", "Vamp", "Verse 2", "Verse 2", "Ending"])
        XCTAssertEqual(SlideScreenshots.missing(in: slides.filter { $0.number != 4 }), [4])
    }

    func testPictureWithoutSlidesReadsNothing() async throws {
        let slides = try await SlideScreenshots.read(images: [grid([])])
        XCTAssertTrue(slides.isEmpty)
    }

    // MARK: Lining up and separating, on made-up sound

    func noise(_ seconds: Int, seed: UInt64) -> [Float] {
        var state = seed
        var low: Float = 0
        return (0..<seconds * Audio.rate).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            low = low * 0.7 + (Float(state >> 40) / Float(1 << 24) - 0.5) * 0.2
            return low
        }
    }

    func testFindsTheOffsetEitherWay() throws {
        let song = noise(130, seed: 1)
        XCTAssertEqual(try Vocals.align([Float](repeating: 0, count: 24_000) + song, with: song), 24_000)
        XCTAssertEqual(try Vocals.align(Array(song.dropFirst(12_000)), with: song), -12_000)
    }

    func testRejectsAnotherSongAndAnotherTempo() {
        let song = noise(130, seed: 1)
        XCTAssertThrowsError(try Vocals.align(noise(130, seed: 2), with: song))
        // 2% faster
        let fast = (0..<Int(Double(song.count) / 1.02)).map { song[Int(Double($0) * 1.02)] }
        XCTAssertThrowsError(try Vocals.align(fast, with: song))
    }

    func testTakesTheInstrumentsOut() throws {
        let drums = noise(12, seed: 3), bass = noise(12, seed: 4)
        let voice = (0..<12 * Audio.rate).map { 0.05 * sin(Float($0) * 2 * .pi * 440 / Float(Audio.rate)) }
        let mix = voice.indices.map { voice[$0] + 0.8 * drums[$0] + 1.3 * bass[$0] }
        let found = try Vocals.isolate(mix, removing: [drums, bass])
        func level(_ x: [Float]) -> Float { (x[16_000..<160_000].reduce(0) { $0 + $1 * $1 } / 144_000).squareRoot() }
        let left = level(voice.indices.map { found[$0] - voice[$0] })
        XCTAssertLessThan(left, level(voice) * 0.25)
        XCTAssertLessThan(left, level(voice.indices.map { mix[$0] - voice[$0] }) * 0.15)
    }
}
