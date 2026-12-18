import Foundation

/// One section of a Prime song, in the song's own beat coordinates.
public struct PrimeSection: Equatable, Sendable {
    public let id: String
    public let type: String
    public let startBeat: Double
    public let endBeat: Double
    public var beats: Double { endBeat - startBeat }

    public init(id: String, type: String, startBeat: Double, endBeat: Double) {
        self.id = id; self.type = type; self.startBeat = startBeat; self.endBeat = endBeat
    }
}

/// A slide change seen in ProPresenter while recording.
public struct SlideClick: Equatable, Sendable {
    public let time: Double     // seconds since recording started
    public var slide: Int       // 1-based slide number, which is the MIDI velocity
    public var group: String    // ProPresenter group name ("Verse 1", "Chorus")
    public var text: String
    /// Seconds to move this slide's cue by after recording; > 0 is later.
    public var nudge: Double = 0
    /// Taken out on the review screen.
    public var removed = false
    /// Added or renumbered on the review screen: always kept as is, never treated as a slip.
    public var edited = false
    /// Timed from a recording of the song: `time` is seconds into the song itself, not since
    /// Record was pressed, so nothing needs lining up.
    public var isExact = false
    /// When its first word is sung. Its cue fires `leadSeconds` before that, but not before `notBefore`.
    public var sung: Double?
    /// The previous line's last word; showing this slide sooner would cut that line off.
    public var notBefore: Double?
    /// Something to check, from timing it ("Not heard, check").
    public var note: String?

    public init(time: Double, slide: Int, group: String, text: String) {
        self.time = time; self.slide = slide; self.group = group; self.text = text
    }
}

public struct PlannedCue: Equatable, Sendable {
    public var click = 0        // index of the SlideClick it came from
    public let slide: Int
    public let sectionId: String
    public let progress: Double // 0-1 within the section, how Prime stores cues
    public let beat: Double     // beat in the played arrangement, from song start
    public let sectionType: String
    public let text: String
    public var time: Double? = nil  // seconds into the song, for songs timed by the clock
}

/// Which slides a bulk move applies to. Interludes and blank slides usually want different
/// timing from the lyrics: lyrics a little early, instrumental slides a little later.
public enum CueGroup: String, CaseIterable, Identifiable, Sendable {
    case all, lyrics, instrumental
    public var id: Self { self }

    public var title: String {
        switch self {
        case .all: "Every slide"
        case .lyrics: "Lyrics (not Interlude or blank)"
        case .instrumental: "Interlude and blank slides"
        }
    }

    public func contains(group: String, text: String) -> Bool {
        switch self {
        case .all: true
        case .lyrics: !Self.isInstrumental(group: group, text: text)
        case .instrumental: Self.isInstrumental(group: group, text: text)
        }
    }

    /// A blank slide, or one in an Interlude, Instrumental, Break, Solo or Turnaround group.
    public static func isInstrumental(group: String, text: String) -> Bool {
        text.isEmpty || ["interlude", "instrumental", "break", "solo", "turn"].contains(CueEngine.family(group) ?? "")
    }
}

public struct CuePlan: Sendable {
    public var cues: [PlannedCue] = []
    public var anchors = 0          // section changes the timing was lined up with
    public var fitError: Double?    // RMS distance of those section changes, in beats
    public var warnings: [String] = []
}

/// Turns recorded slide clicks into Prime cue positions.
///
/// Prime knows where every section starts but nothing about when we clicked.
/// Each click that enters a new ProPresenter group ("Verse 1", "Chorus") is
/// paired with the matching Prime section start, and a straight line through
/// those pairs maps click time to song beat, so section-change clicks land on
/// their section starts. Every cue then fires `leadSeconds` earlier, which
/// covers the delay between Prime sending MIDI and ProPresenter changing slides.
public enum CueEngine {
    static let families = ["prechorus", "chorus", "verse", "bridge", "tag", "intro", "outro",
                           "interlude", "instrumental", "refrain", "turn", "end", "break", "solo"]

    /// "Verse 2", "verse_2", "Down Chorus", "chorus_2" -> "verse" / "chorus"
    public static func family(_ name: String) -> String? {
        var s = name.lowercased().filter(\.isLetter)
        if s.hasPrefix("down") { s.removeFirst(4) }
        return families.first { s.hasPrefix($0) }
    }

    public static func plan(clicks raw: [SlideClick], arrangement all: [PrimeSection],
                            tempo: Double, leadSeconds: Double) -> CuePlan {
        var plan = CuePlan()
        let arrangement = all.filter { $0.beats > 0 }
        guard !arrangement.isEmpty else {
            plan.warnings.append("This song has no sections in Prime.")
            return plan
        }
        let (kept, takenBack) = cleaned(raw)
        let clicks = kept.map { raw[$0] }
        if !takenBack.isEmpty { plan.warnings.append(takenBackNote(takenBack.count)) }

        var starts: [Double] = []
        var total = 0.0
        for s in arrangement { starts.append(total); total += s.beats }
        let nominal = tempo > 0 ? tempo / 60 : 2

        let entries: [(time: Double, family: String)] = clicks.indices.compactMap { i in
            guard let f = family(clicks[i].group), i == 0 || clicks[i - 1].group != clicks[i].group
            else { return nil }
            return (clicks[i].time, f)
        }
        func sections(of f: String) -> [Int] {
            arrangement.indices.filter { family(arrangement[$0].type) == f }
        }
        // Start from the first verse click landing on the first verse, at the song's tempo.
        guard let first = entries.first(where: { $0.family == "verse" }) ?? entries.first,
              let firstSection = sections(of: first.family).first else {
            plan.warnings.append("None of the ProPresenter groups (Verse 1, Chorus…) match a section "
                                 + "in Prime, so there was nothing to line the timing up with.")
            return plan
        }
        var slope = nominal
        var intercept = starts[firstSection] - nominal * first.time
        var pairs: [(time: Double, beat: Double)] = []
        var slopeRejected = false
        for _ in 0..<3 {
            let matched: [(time: Double, beat: Double)] = entries.compactMap { e in
                let predicted = intercept + slope * e.time
                guard let best = sections(of: e.family).min(by: {
                    abs(starts[$0] - predicted) < abs(starts[$1] - predicted)
                }), abs(starts[best] - predicted) <= max(8, arrangement[best].beats / 2) else { return nil }
                return (e.time, starts[best])
            }
            guard !matched.isEmpty else { break }
            pairs = matched
            (slope, intercept, slopeRejected) = fit(pairs, nominal: nominal)
        }
        // A section change clicked well off the beat (a late click, a slip) shouldn't drag the
        // rest. Fitting the line without it shows it up: while at least 3 others remain, leave out
        // the one furthest from the line through the others, if that's more than 4 beats.
        var off = 0
        while pairs.count > 3 {
            let worst = pairs.indices.map { i -> (Int, Double) in
                var others = pairs
                others.remove(at: i)
                let line = fit(others, nominal: nominal)
                return (i, abs(line.intercept + line.slope * pairs[i].time - pairs[i].beat))
            }.max { $0.1 < $1.1 }!
            guard worst.1 > 4 else { break }
            pairs.remove(at: worst.0)
            off += 1
            (slope, intercept, slopeRejected) = fit(pairs, nominal: nominal)
        }
        if off > 0 {
            plan.warnings.append("\(off) section change(s) were clicked well off the beat, so the timing "
                                 + "follows the other \(pairs.count). Check the slides around them.")
        }
        plan.anchors = pairs.count
        if !pairs.isEmpty {
            let sq = pairs.map { pow(intercept + slope * $0.time - $0.beat, 2) }.reduce(0, +)
            plan.fitError = (sq / Double(pairs.count)).squareRoot()
        }
        if slopeRejected {
            plan.warnings.append("The time between section changes didn't match the song's tempo, so "
                                 + "the song's tempo was used instead. Did the song stop, loop, or jump?")
        }
        if let err = plan.fitError, err > 2 {
            plan.warnings.append(String(format: "Section changes were off by about %.1f beats on "
                                        + "average. Check the result, or record it again.", err))
        }

        var firstIndex: [String: Int] = [:]
        for (i, s) in arrangement.enumerated() where firstIndex[s.id] == nil { firstIndex[s.id] = i }
        var repeated: [String] = []
        var early = 0
        for (k, c) in clicks.enumerated() {
            // Rounded to a quarter beat before the nudge, so a small nudge always counts.
            var beat = ((intercept + slope * (c.time - leadSeconds)) * 4).rounded() / 4 + slope * c.nudge
            if beat < 0 { early += 1 }
            beat = min(max(beat, 0), total - 0.01)
            beat = keptInSection(beat, clicked: intercept + slope * c.time, starts: starts,
                                 plays: { firstIndex[arrangement[$0].id] == $0 })
            let i = starts.lastIndex { $0 <= beat } ?? 0
            let s = arrangement[i]
            // Cues belong to a section, so a section Prime plays twice fires them both times.
            guard firstIndex[s.id] == i else {
                if !repeated.contains(s.type) { repeated.append(s.type) }
                continue
            }
            plan.cues.append(PlannedCue(
                click: kept[k], slide: c.slide, sectionId: s.id,
                progress: ((beat - starts[i]) / s.beats * 1_000_000).rounded() / 1_000_000,
                beat: beat, sectionType: s.type, text: c.text))
        }
        if early > 0 {
            plan.warnings.append("\(early) slide(s) were clicked before the song started; "
                                 + "they'll fire at the very start.")
        }
        if !repeated.isEmpty {
            plan.warnings.append(repeatedNote(repeated))
        }
        return plan
    }

    /// Timing for a song with no sections in Prime (tempo changes, uploaded songs). Prime stores
    /// these cues as a fraction of the whole song, so the clicks only need lining up with the
    /// song once: `firstSlideAt` is where the first click lands, in seconds into the song
    /// (nil keeps the recorded timing, right when Record and Play were pressed together).
    public static func planByTime(clicks raw: [SlideClick], duration: Double, firstSlideAt: Double?,
                                  leadSeconds: Double) -> CuePlan {
        var plan = CuePlan()
        let (kept, takenBack) = cleaned(raw)
        let clicks = kept.map { raw[$0] }
        guard let first = clicks.first, duration > 0 else { return plan }
        if !takenBack.isEmpty { plan.warnings.append(takenBackNote(takenBack.count)) }
        let offset = (firstSlideAt ?? first.time) - first.time
        var early = 0
        var late = 0
        for (k, c) in clicks.enumerated() {
            var t = c.time + c.nudge + offset - leadSeconds
            if t < 0 { early += 1 }
            if t > duration { late += 1 }
            t = min(max((t * 100).rounded() / 100, 0), duration - 0.01)
            plan.cues.append(PlannedCue(
                click: kept[k], slide: c.slide, sectionId: "",
                progress: (t / duration * 1_000_000).rounded() / 1_000_000,
                beat: 0, sectionType: c.group, text: c.text, time: t))
        }
        if early > 0 {
            plan.warnings.append("\(early) slide(s) land before the song starts; they'll fire at the very start.")
        }
        if late > 0 {
            plan.warnings.append("\(late) slide(s) land after the song ends; they'll fire at the very end. "
                                 + "Is the first slide's time right?")
        }
        return plan
    }

    /// When a click timed from a recording fires, in seconds into the song, before any nudge.
    /// Blank slides have no sung word and stay exactly where they were put.
    public static func fireTime(_ c: SlideClick, lead: Double) -> Double {
        guard let sung = c.sung else { return max(0, c.time) }
        // A slide up less than a second early is worse than losing the very end of the line before,
        // which has been read by then: give up to half a second of its last word to get there.
        let hold = c.notBefore.map { min($0, max(sung - 1, $0 - 0.5)) } ?? 0
        return max(0, min(max(sung - lead, hold), sung))
    }

    /// A cue moved early out of its section into a repeat of one that already played can't be stored
    /// there (it would fire the first time too) and would be lost, so it stops at its own section's start.
    /// `clicked` is the beat the slide belongs on, before any lead or nudge.
    private static func keptInSection(_ beat: Double, clicked: Double, starts: [Double],
                                      plays isFirst: (Int) -> Bool) -> Double {
        guard let i = starts.lastIndex(where: { $0 <= beat }), !isFirst(i),
              let own = starts.lastIndex(where: { $0 <= clicked + 1 }), own > i, isFirst(own) else { return beat }
        return starts[own]
    }

    /// Cues for clicks timed from a recording: their times are already positions in the song.
    public static func planExact(clicks: [SlideClick], song: PrimeSong, leadSeconds: Double) -> CuePlan {
        var plan = CuePlan()
        let arrangement = song.arrangement.filter { $0.beats > 0 }
        var starts: [Double] = []
        var total = 0.0
        for s in arrangement { starts.append(total); total += s.beats }
        let duration = song.hasSections ? total * 60 / max(song.tempo, 1) : song.duration ?? 0
        guard duration > 0 else { return plan }
        var firstIndex: [String: Int] = [:]
        for (i, s) in arrangement.enumerated() where firstIndex[s.id] == nil { firstIndex[s.id] = i }
        var repeated: [String] = []
        var tight = 0
        for (k, c) in clicks.enumerated() where !c.removed {
            let time = min(max(fireTime(c, lead: leadSeconds) + c.nudge, 0), duration - 0.01)
            if let sung = c.sung, sung - time < 0.9, sung >= 1 { tight += 1 }
            guard song.hasSections else {
                plan.cues.append(PlannedCue(click: k, slide: c.slide, sectionId: "",
                                            progress: (time / duration * 1_000_000).rounded() / 1_000_000,
                                            beat: 0, sectionType: c.group, text: c.text, time: time))
                continue
            }
            let beat = keptInSection(min(time * song.tempo / 60, total - 0.01),
                                     clicked: (c.sung ?? c.time) * song.tempo / 60, starts: starts,
                                     plays: { firstIndex[arrangement[$0].id] == $0 })
            let i = starts.lastIndex { $0 <= beat } ?? 0
            let s = arrangement[i]
            guard firstIndex[s.id] == i else {
                if !repeated.contains(s.type) { repeated.append(s.type) }
                continue
            }
            plan.cues.append(PlannedCue(click: k, slide: c.slide, sectionId: s.id,
                                        progress: ((beat - starts[i]) / s.beats * 1_000_000).rounded() / 1_000_000,
                                        beat: beat, sectionType: s.type, text: c.text, time: time))
        }
        let unsure = clicks.filter { !$0.removed && $0.note != nil }.count
        if unsure > 0 {
            plan.warnings.append("\(unsure) slide\(unsure == 1 ? " wasn't" : "s weren't") heard clearly in the recording. "
                                 + "Check the ones marked in the list.")
        }
        if tight > 0 {
            plan.warnings.append("\(tight) slide\(tight == 1 ? " shows" : "s show") less than a second before "
                                 + "\(tight == 1 ? "it's" : "they're") sung, because the line before is still going. "
                                 + "If a sung line is split across two slides, moving the split fixes it.")
        }
        if !repeated.isEmpty { plan.warnings.append(repeatedNote(repeated)) }
        return plan
    }

    /// The clicks that become cues: see `cleaned`.
    public static func deslip(_ raw: [SlideClick]) -> [SlideClick] {
        cleaned(raw).kept.map { raw[$0] }
    }

    /// Indices of the clicks that become cues, and of those dropped as shown early and taken back. Left out:
    /// - clicks removed on the review screen;
    /// - a slide replaced within 0.6 s, a slip of the finger rather than a line;
    /// - slides shown early and then taken back: 17, 18, back to 17, then 18 again keeps the
    ///   first 17 and the last 18. Only for a short detour (up to 2 slides, within 10 s), since
    ///   going back further is more likely a section played again.
    /// Clicks added or renumbered on the review screen are always kept.
    public static func cleaned(_ raw: [SlideClick]) -> (kept: [Int], takenBack: [Int]) {
        let live = raw.indices.filter { !raw[$0].removed }
        var kept: [Int] = []
        var takenBack: [Int] = []
        for (k, i) in live.enumerated() {
            let c = raw[i]
            if c.edited || c.isExact { kept.append(i); continue }
            if k + 1 < live.count, !raw[live[k + 1]].edited, raw[live[k + 1]].time - c.time < 0.6 { continue }
            if let last = kept.last, c.slide < raw[last].slide,
               let j = kept.lastIndex(where: { raw[$0].slide == c.slide }),
               kept.count - 1 - j <= 2, !kept[(j + 1)...].contains(where: { raw[$0].edited }),
               c.time - raw[kept[j + 1]].time <= 10 {
                takenBack += kept[(j + 1)...]
                kept.removeSubrange((j + 1)...)
                continue
            }
            kept.append(i)
        }
        return (kept, takenBack)
    }

    static func repeatedNote(_ types: [String]) -> String {
        "Prime plays the same section more than once (" + types.joined(separator: ", ") + "). Its cues fire every "
            + "time it plays, so slides clicked during the repeat were left out."
    }

    static func takenBackNote(_ n: Int) -> String {
        (n == 1 ? "Left out 1 slide that was clicked early and then taken back" : "Left out \(n) slides that were clicked early and then taken back")
            + "; the click after going back is used instead. Select it in the list to put it back."
    }

    /// Least-squares line through (time, beat). Keeps the song's tempo when there are too
    /// few points or the fitted tempo is more than 10% off, which means the take wasn't straight.
    static func fit(_ pairs: [(time: Double, beat: Double)], nominal: Double)
        -> (slope: Double, intercept: Double, rejected: Bool) {
        let n = Double(pairs.count)
        let mt = pairs.map(\.time).reduce(0, +) / n
        let mb = pairs.map(\.beat).reduce(0, +) / n
        let vt = pairs.map { ($0.time - mt) * ($0.time - mt) }.reduce(0, +)
        var slope = nominal
        var rejected = false
        if pairs.count >= 2, vt > 1 {
            let s = pairs.map { ($0.time - mt) * ($0.beat - mb) }.reduce(0, +) / vt
            if abs(s / nominal - 1) < 0.1 { slope = s } else { rejected = true }
        }
        return (slope, mb - slope * mt, rejected)
    }
}
