import Foundation

/// A word heard in a recording, in seconds from the start of the song.
public struct HeardWord: Equatable, Sendable {
    public var time: Double
    public let text: String

    public init(time: Double, text: String) { self.time = time; self.text = text }
}

/// One slide of the presentation, in the order it's played.
public struct DeckSlide: Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var number: Int      // 1-based slide number, which is the MIDI velocity
    public var group: String
    public var text: String

    public init(number: Int, group: String, text: String) {
        self.number = number; self.group = group; self.text = text
    }

    public var isBlank: Bool { SungTiming.words(text).isEmpty }
}

/// Lines a presentation's slides up with the words heard in a recording.
///
/// Both run in the same order, so this is a sequence alignment: every slide word is paired with
/// a heard word, or skipped, keeping the order. Misheard words ("bridge" for "branch") still
/// pair up by position between words that were heard right, and singing that has no slide
/// (an intro, ad libs) is passed over.
public enum SungTiming {
    public struct Placement: Equatable, Sendable {
        public let slide: DeckSlide
        /// When its first word is sung; nil for blank slides.
        public var sung: Double?
        /// When its last word starts.
        public var lastWord: Double?
        /// Share of its words that were heard, 0-1.
        public var heard: Double
        /// Placed between its neighbors because too little of it was heard.
        public var guessed = false
    }

    /// A slide change can't come before the previous line's last word has started, plus this.
    static let afterLastWord = 0.12
    /// How long a line stays up after its last word starts, before a blank slide.
    static let holdBeforeBlank = 1.6

    public static func words(_ text: String) -> [String] {
        text.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .replacingOccurrences(of: "\u{2019}", with: "").replacingOccurrences(of: "'", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Spellings a transcript mixes up that sound the same when sung.
    private static let sameSound: [String: String] = ["o": "oh", "ooh": "oh", "til": "till", "thru": "through",
                                                      "alleluia": "hallelujah", "immanuel": "emmanuel"]

    /// 1 for the same word, down to 0 for nothing alike.
    static func similarity(_ a: String, _ b: String) -> Double {
        let a = Array(sameSound[a] ?? a), b = Array(sameSound[b] ?? b)
        if a == b { return 1 }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let next = min(row[j] + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = row[j]
                row[j] = next
            }
        }
        return 1 - Double(row[b.count]) / Double(max(a.count, b.count))
    }

    /// Where each slide is sung, in the slides' order.
    public static func place(_ slides: [DeckSlide], heard: [HeardWord]) -> [Placement] {
        let spoken: [(time: Double, text: String)] = heard.flatMap { h in words(h.text).map { (h.time, $0) } }
        var wanted: [(slide: Int, position: Int, text: String)] = []
        for (i, s) in slides.enumerated() {
            for (k, w) in words(s.text).enumerated() { wanted.append((i, k, w)) }
        }
        let match = align(wanted.map { ($0.slide, $0.text) }, spoken)

        var result = slides.map { Placement(slide: $0, sung: nil, lastWord: nil, heard: 0) }
        // A sung word takes about this long, for words that weren't heard themselves.
        let gaps = zip(spoken.dropFirst(), spoken).map { $0.time - $1.time }.filter { $0 > 0.05 && $0 < 2 }.sorted()
        let pace = gaps.isEmpty ? 0.5 : gaps[gaps.count / 2]
        var byWord: [Int: [(position: Int, time: Double, heardIndex: Int, good: Bool)]] = [:]
        for (w, m) in match.enumerated() {
            guard let m else { continue }
            byWord[wanted[w].slide, default: []].append(
                (wanted[w].position, spoken[m].time, m, similarity(wanted[w].text, spoken[m].text) >= 0.6))
        }
        var lastUsed = -1
        for i in slides.indices {
            let count = words(slides[i].text).count
            guard count > 0, let found = byWord[i], let first = found.first, let last = found.last else { continue }
            result[i].heard = Double(found.filter(\.good).count) / Double(count)
            guard result[i].heard >= 0.34 else { continue }
            // Leading words that weren't paired: the heard words just before are them, misheard, when
            // they follow on closely; otherwise step back at the song's pace.
            var sung = first.time
            var h = first.heardIndex
            for _ in 0..<first.position {
                if h - 1 > lastUsed, spoken[h].time - spoken[h - 1].time < 1.5 { h -= 1; sung = spoken[h].time }
                else { sung -= pace }
            }
            result[i].sung = max(0, sung)
            result[i].lastWord = max(last.time + Double(count - 1 - last.position) * pace, result[i].sung!)
            lastUsed = last.heardIndex
        }
        fillGaps(&result)
        return result
    }

    /// Slides that weren't heard sit evenly between the ones around them, marked as guesses.
    private static func fillGaps(_ p: inout [Placement]) {
        let lyric = p.indices.filter { !p[$0].slide.isBlank }
        guard lyric.contains(where: { p[$0].sung != nil }) else { return }
        var k = 0
        while k < lyric.count {
            guard p[lyric[k]].sung == nil else { k += 1; continue }
            var end = k
            while end < lyric.count, p[lyric[end]].sung == nil { end += 1 }
            let before = k > 0 ? p[lyric[k - 1]].lastWord ?? p[lyric[k - 1]].sung : nil
            let after = end < lyric.count ? p[lyric[end]].sung : nil
            let n = Double(end - k)
            for (j, i) in lyric[k..<end].enumerated() {
                let time: Double = switch (before, after) {
                case let (b?, a?): b + (a - b) * Double(j + 1) / (n + 1)
                case let (b?, nil): b + 5 * Double(j + 1)
                case let (nil, a?): max(0, a - 5 * (n - Double(j)))
                default: 0
                }
                p[i].sung = time
                p[i].lastWord = time
                p[i].guessed = true
            }
            k = end
        }
    }

    /// For each wanted word, the index of the heard word it pairs with. Needleman-Wunsch with a
    /// cheap gap for passing over heard words, and a pull towards words of one slide being sung together.
    static func align(_ wanted: [(slide: Int, text: String)], _ spoken: [(time: Double, text: String)]) -> [Int?] {
        let n = wanted.count, m = spoken.count
        guard n > 0, m > 0 else { return Array(repeating: nil, count: n) }
        let skipWanted = -0.7, openGap = -0.6, extendGap = -0.02
        let none = -1e18
        // pair: wanted[i-1] is paired with spoken[j-1]. rest: anything else, best so far; in a gap.
        var pair = [Double](repeating: none, count: (n + 1) * (m + 1))
        var gap = pair
        var fromPair = [Int8](repeating: 0, count: (n + 1) * (m + 1))
        var fromGap = fromPair
        func at(_ i: Int, _ j: Int) -> Int { i * (m + 1) + j }
        gap[at(0, 0)] = 0
        for j in 1...m { gap[at(0, j)] = 0; fromGap[at(0, j)] = 1 }   // singing before the first slide is free
        var cache: [String: Double] = [:]
        for i in 1...n {
            gap[at(i, 0)] = skipWanted * Double(i)
            fromGap[at(i, 0)] = 3
            for j in 1...m {
                let key = wanted[i - 1].text + " " + spoken[j - 1].text
                let like = cache[key] ?? similarity(wanted[i - 1].text, spoken[j - 1].text)
                cache[key] = like
                var score = like >= 0.6 ? 2 * like : -0.9 + like
                if like >= 0.6, wanted[i - 1].text.count <= 3 { score *= 0.6 }   // "the", "and" say little
                let p = pair[at(i - 1, j - 1)], g = gap[at(i - 1, j - 1)]
                var viaPair = p
                // Two words of a slide sung far apart are probably not the same time through.
                if i > 1, j > 1, wanted[i - 2].slide == wanted[i - 1].slide,
                   spoken[j - 1].time - spoken[j - 2].time > 6 { viaPair -= 1.5 }
                pair[at(i, j)] = score + max(viaPair, g)
                fromPair[at(i, j)] = viaPair >= g ? 1 : 2

                let last = i == n ? 0.0 : 1.0   // singing after the last slide is free
                let options = [(gap[at(i, j - 1)] + extendGap * last, Int8(1)),
                               (pair[at(i, j - 1)] + openGap * last, Int8(2)),
                               (gap[at(i - 1, j)] + skipWanted, Int8(3)),
                               (pair[at(i - 1, j)] + skipWanted, Int8(4))]
                let best = options.max { $0.0 < $1.0 }!
                gap[at(i, j)] = best.0
                fromGap[at(i, j)] = best.1
            }
        }
        var result = [Int?](repeating: nil, count: n)
        var i = n, j = m
        var inPair = pair[at(n, m)] > gap[at(n, m)]
        while i > 0 || j > 0 {
            if inPair {
                result[i - 1] = j - 1
                inPair = fromPair[at(i, j)] == 1
                i -= 1; j -= 1
            } else {
                switch fromGap[at(i, j)] {
                case 1: j -= 1
                case 2: j -= 1; inPair = true
                case 3: i -= 1
                case 4: i -= 1; inPair = true
                default: return result
                }
            }
        }
        return result
    }

    // MARK: Into cues

    /// Turns placements into clicks for the review screen. `sections` are in played order with
    /// their start in seconds, to give a run of blank slides (Vamp, Ending) sensible places.
    public static func clicks(_ placed: [Placement], duration: Double, lead: Double,
                              sections: [(type: String, start: Double)] = []) -> [SlideClick] {
        var clicks: [SlideClick] = []
        for (i, p) in placed.enumerated() where !p.slide.isBlank {
            var click = SlideClick(time: p.sung ?? 0, slide: p.slide.number, group: p.slide.group, text: p.slide.text)
            click.sung = p.sung ?? 0
            if i > 0, !placed[i - 1].slide.isBlank { click.notBefore = placed[i - 1].lastWord.map { $0 + afterLastWord } }
            if p.guessed { click.note = "Not heard, check" }
            else if p.heard < 0.6 { click.note = "Partly heard, check" }
            click.isExact = true
            clicks.append(click)
        }
        var fires = clicks.map { CueEngine.fireTime($0, lead: lead) }

        var i = 0
        while i < placed.count {
            guard placed[i].slide.isBlank else { i += 1; continue }
            var end = i
            while end < placed.count, placed[end].slide.isBlank { end += 1 }
            let run = Array(placed[i..<end])
            let next = placed[i..<placed.count].firstIndex { !$0.slide.isBlank }
                .flatMap { n in clicks.firstIndex { $0.slide == placed[n].slide.number }.map { fires[$0] } }
            let limit = next ?? duration
            let after = i > 0 ? placed[i - 1].lastWord.map { $0 + holdBeforeBlank } : nil
            var time = after ?? min(5, limit / 2)
            // Not enough room to clear the screen properly: go halfway to the next line.
            if next != nil, limit - time < 0.8 * Double(run.count) {
                time = ((placed[max(i - 1, 0)].lastWord ?? 0) + limit) / 2
            }
            for (k, p) in run.enumerated() {
                if k > 0 {
                    let family = CueEngine.family(p.slide.group)
                    let section = sections.first {
                        $0.start > time + 1 && $0.start < limit - 1 && family != nil && CueEngine.family($0.type) == family
                    }
                    time = section.map { $0.start + 1 } ?? time + (limit - time) / Double(run.count - k + 1)
                }
                var click = SlideClick(time: max(0, time), slide: p.slide.number, group: p.slide.group, text: "")
                click.isExact = true
                clicks.append(click)
                fires.append(click.time)
            }
            i = end
        }
        let order = Dictionary(placed.enumerated().map { ($1.slide.number, $0) }, uniquingKeysWith: { a, _ in a })
        return clicks.sorted { (order[$0.slide] ?? 0) < (order[$1.slide] ?? 0) }
    }

    /// Words heard in the recording, moved to where this version of the song plays them. Prime can
    /// leave sections out, repeat them or reorder them; the recording is always the whole song.
    public static func arranged(_ heard: [HeardWord], song: PrimeSong) -> [HeardWord] {
        guard song.hasSections, song.tempo > 0, let origin = song.sections.first?.startBeat else { return heard }
        let secondsPerBeat = 60 / song.tempo
        var result: [HeardWord] = []
        var played = 0.0
        for s in song.arrangement where s.beats > 0 {
            let from = (s.startBeat - origin) * secondsPerBeat
            let length = s.beats * secondsPerBeat
            for w in heard where w.time >= from && w.time < from + length {
                result.append(HeardWord(time: played + w.time - from, text: w.text))
            }
            played += length
        }
        return result
    }
}
