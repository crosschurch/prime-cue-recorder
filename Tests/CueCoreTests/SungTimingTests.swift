import XCTest
@testable import CueCore

final class SungTimingTests: XCTestCase {
    /// Words half a second apart from `start`.
    func sing(_ line: String, at start: Double) -> [HeardWord] {
        line.split(separator: " ").enumerated().map { HeardWord(time: start + Double($0) * 0.5, text: String($1)) }
    }
    func deck(_ slides: [(String, String)]) -> [DeckSlide] {
        slides.enumerated().map { DeckSlide(number: $0 + 1, group: $1.0, text: $1.1) }
    }

    func testPlacesLinesPastAdLibsMishearingsAndRepeats() {
        let slides = deck([("Intro", ""), ("Verse 1", "Morning over mountain water"), ("Chorus", "Lift the lantern higher"),
                           ("Chorus", "Carry every ember home"), ("Verse 2", "Evening under quiet cedar"),
                           ("Chorus", "Lift the lantern higher"), ("Chorus", "Carry every ember home")])
        let heard = sing("oh yeah come on", at: 3) + sing("morning over fountain water", at: 12) + sing("lift the lantern tire", at: 18)
            + sing("carry every amber home", at: 24) + sing("sing it out", at: 30) + sing("evening under quite cedar", at: 40)
            + sing("lift the lantern higher", at: 46) + sing("carry every ember home", at: 52)
        let placed = SungTiming.place(slides, heard: heard)
        XCTAssertEqual(placed.map(\.sung), [nil, 12, 18, 24, 40, 46, 52])
        XCTAssertEqual(placed[1].lastWord, 13.5)
        XCTAssertFalse(placed.contains(where: \.guessed))
    }

    func testMisheardFirstWordStillSetsTheStart() {
        let placed = SungTiming.place(deck([("V", "Branches hold the summer")]), heard: sing("xylo hold the summer", at: 10))
        XCTAssertEqual(placed[0].sung, 10)
    }

    func testSlideThatIsNotHeardSitsBetweenItsNeighborsAndIsMarked() {
        let slides = deck([("V", "Morning over mountain water"), ("V", "Zebra quilts jumping"), ("V", "Evening under quiet cedar")])
        let placed = SungTiming.place(slides, heard: sing("morning over mountain water", at: 10) + sing("evening under quiet cedar", at: 20))
        XCTAssertTrue(placed[1].guessed)
        XCTAssertEqual(placed[1].sung!, (11.5 + 20) / 2, accuracy: 0.01)
        XCTAssertNotNil(SungTiming.clicks(placed, duration: 60, lead: 1.5)[1].note)
    }

    func testNothingHeardPlacesNothing() {
        XCTAssertNil(SungTiming.place(deck([("V", "Morning over mountain")]), heard: [])[0].sung)
    }

    func testLeadWaitsForTheLineBefore() {
        var c = SlideClick(time: 20, slide: 2, group: "", text: "x")
        c.sung = 20
        XCTAssertEqual(CueEngine.fireTime(c, lead: 1.5), 18.5)
        c.notBefore = 18.8                                              // still more than a second early
        XCTAssertEqual(CueEngine.fireTime(c, lead: 1.5), 18.8)
        c.notBefore = 19.3                                              // gives up some of the last word for a full second
        XCTAssertEqual(CueEngine.fireTime(c, lead: 1.5), 19, accuracy: 1e-9)
        c.notBefore = 19.8                                              // but never more than half a second of it
        XCTAssertEqual(CueEngine.fireTime(c, lead: 1.5), 19.3, accuracy: 1e-9)
        c.sung = 0.5; c.notBefore = nil
        XCTAssertEqual(CueEngine.fireTime(c, lead: 1.5), 0)
    }

    func testBlanksClearAfterTheLastWordAndBeforeTheNextLine() {
        let slides = deck([("Intro", ""), ("V", "Morning over mountain water"), ("Vamp", ""), ("V", "Evening under quiet cedar"), ("Vamp", ""), ("Ending", "")])
        let placed = SungTiming.place(slides, heard: sing("morning over mountain water", at: 12) + sing("evening under quiet cedar", at: 30))
        let clicks = SungTiming.clicks(placed, duration: 60, lead: 1.5, sections: [("outro", 40), ("end", 50)])
        XCTAssertEqual(clicks.map(\.slide), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(clicks[0].time, 5)
        XCTAssertEqual(clicks[2].time, 13.5 + 1.6, accuracy: 0.01)
        XCTAssertEqual(clicks[4].time, 31.5 + 1.6, accuracy: 0.01)
        XCTAssertEqual(clicks[5].time, 51)      // "Ending" goes with Prime's end section
    }

    func testBlankBetweenTightLinesStaysBetweenThem() {
        let slides = deck([("V", "Morning over mountain water"), ("Vamp", ""), ("V", "Evening under quiet cedar")])
        let placed = SungTiming.place(slides, heard: sing("morning over mountain water", at: 12) + sing("evening under quiet cedar", at: 16))
        let clicks = SungTiming.clicks(placed, duration: 60, lead: 1.5)
        XCTAssertGreaterThan(clicks[1].time, 13.5)
        XCTAssertLessThan(clicks[1].time, CueEngine.fireTime(clicks[2], lead: 1.5))
    }

    // 120 BPM; Prime's first beat is 1.
    let verse = PrimeSection(id: "v", type: "verse_1", startBeat: 1, endBeat: 17)
    let chorus = PrimeSection(id: "c", type: "chorus", startBeat: 17, endBeat: 33)
    let outro = PrimeSection(id: "o", type: "outro", startBeat: 33, endBeat: 49)
    func song(_ arrangement: [PrimeSection]) -> PrimeSong {
        PrimeSong(versionId: "x", name: "", tempo: 120, sections: [verse, chorus, outro], arrangement: arrangement)
    }

    func testHeardWordsFollowThisVersionsArrangement() {
        let heard = [HeardWord(time: 2, text: "verse"), HeardWord(time: 9, text: "chorus"), HeardWord(time: 17, text: "outro")]
        // Verse is 0-8 s, chorus 8-16, outro 16-24 in the recording; this version skips the verse and repeats the chorus.
        let moved = SungTiming.arranged(heard, song: song([chorus, chorus, outro]))
        XCTAssertEqual(moved, [HeardWord(time: 1, text: "chorus"), HeardWord(time: 9, text: "chorus"), HeardWord(time: 17, text: "outro")])
    }

    func testExactPlanKeepsTimesAndLeavesOutRepeats() {
        func click(_ t: Double, _ n: Int) -> SlideClick {
            var c = SlideClick(time: t, slide: n, group: "V", text: "x"); c.sung = t; c.isExact = true; return c
        }
        let plan = CueEngine.planExact(clicks: [click(5, 1), click(9, 2), click(18, 3)], song: song([verse, chorus, chorus]), leadSeconds: 1)
        XCTAssertEqual(plan.cues.map(\.slide), [1, 2])
        XCTAssertEqual(plan.cues[0].sectionId, "v")
        XCTAssertEqual(plan.cues[0].progress, 0.5)      // 4 s = beat 8 of 16
        XCTAssertEqual(plan.cues[1].sectionId, "c")     // 8 s is exactly the chorus
        XCTAssertEqual(plan.cues[1].progress, 0)
        XCTAssertEqual(plan.warnings.count, 1)
    }

    func testExactPlanWithoutSections() {
        var c = SlideClick(time: 50, slide: 1, group: "V", text: "x"); c.sung = 50; c.isExact = true
        let whole = PrimeSong(versionId: "x", name: "", tempo: 100, sections: [], arrangement: [], duration: 200)
        XCTAssertEqual(CueEngine.planExact(clicks: [c], song: whole, leadSeconds: 2).cues.map(\.progress), [0.24])
    }

    /// Verse, chorus, the same chorus again, then the outro's first line: showing it early would put it in
    /// the repeated chorus, where Prime would fire it twice. It used to disappear.
    func testLineMovedEarlierIntoARepeatedSectionStopsAtItsOwnSection() {
        var c = SlideClick(time: 24, slide: 5, group: "Outro", text: "x"); c.sung = 24; c.isExact = true
        c.nudge = -0.5
        let exact = CueEngine.planExact(clicks: [c], song: song([verse, chorus, chorus, outro]), leadSeconds: 1)
        XCTAssertEqual(exact.cues.map(\.sectionId), ["o"])
        XCTAssertEqual(exact.cues.map(\.progress), [0])

        let clicks = [("Verse 1", 0.0), ("Chorus", 8.0), ("Outro", 24.0)].enumerated().map {
            SlideClick(time: $1.1, slide: $0 + 1, group: $1.0, text: "x")
        }
        let moved = clicks.map { c in var c = c; c.nudge = -0.5; return c }
        let plan = CueEngine.plan(clicks: moved, arrangement: [verse, chorus, chorus, outro], tempo: 120, leadSeconds: 0.5)
        XCTAssertEqual(plan.cues.map(\.slide), [1, 2, 3])
        XCTAssertEqual(plan.cues.last?.sectionId, "o")
    }

    func testSmallMovesCountAtSlowTempos() {
        let clicks = [("Verse 1", 0.0), ("Verse 1", 5.0), ("Chorus", 16.0)].enumerated().map {
            SlideClick(time: $1.1, slide: $0 + 1, group: $1.0, text: "x")
        }
        func beat(_ nudge: Double) -> Double {
            var c = clicks; c[1].nudge = nudge
            return CueEngine.plan(clicks: c, arrangement: [verse, chorus, outro], tempo: 60, leadSeconds: 0).cues[1].beat
        }
        XCTAssertEqual(beat(0) - beat(-0.1), 0.1, accuracy: 1e-6)
    }
}
