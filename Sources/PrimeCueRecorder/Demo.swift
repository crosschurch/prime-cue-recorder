#if DEBUG
import AppKit
import CueCore
import CueListen

/// PCR_DEMO=ready|recording|review|timing|timed|tap|offline|edit|waiting|saved|shift|access|update swift run (add -clock for a song without sections) — sample data for checking the UI
/// without ProPresenter or a Prime library.
extension AppModel {
    func loadDemo(_ demo: String) {
        let clock = demo.hasSuffix("-clock")
        let phase = clock ? String(demo.dropLast(6)) : demo
        ppPort = ""  // so nothing tries to reach a real ProPresenter
        let sections = [("intro", 8), ("verse_1", 32), ("chorus", 32), ("verse_2", 32), ("chorus_2", 32),
                        ("bridge", 32), ("outro", 16)]
        var start = 0.0
        let arrangement = sections.enumerated().map { i, s in
            defer { start += Double(s.1) }
            return PrimeSection(id: "\(i)", type: s.0, startBeat: start, endBeat: start + Double(s.1))
        }
        setlists = [Setlist(id: "s", name: "Sunday Morning", serviceDate: "2026-10-18")]
        setlistId = "s"
        songs = [
            SetlistSong(id: "a", name: "Holy Forever", versionName: "", lyricCues: 31, playlistCues: [3], isActive: false),
            SetlistSong(id: "v", name: "Goodness of God", versionName: "", lyricCues: 0, isActive: true),
            SetlistSong(id: "b", name: "Host & Announcements", versionName: "", lyricCues: 0, hasSections: false, isMusic: false,
                        isActive: false),
            SetlistSong(id: "c", name: "What A God (Live)", versionName: "", lyricCues: 0, playlistCues: [7], isActive: false),
            SetlistSong(id: "d", name: "What a God / He Wears a Crown", versionName: "", lyricCues: 44,
                        playlistCues: [8, 9], isActive: false),
        ]
        playlists = [PPPlaylist(id: "p", name: "10/18 Sunday")]
        playlistId = "p"
        playlistItems = [
            PPPlaylistItem(id: "0", name: "Pre-Service", index: 0, type: "header"),
            PPPlaylistItem(id: "1", name: "Countdown", index: 1, type: "media"),
            PPPlaylistItem(id: "2", name: "Holy Forever", index: 2, type: "presentation"),
            PPPlaylistItem(id: "3", name: "Goodness of God", index: 3, type: "presentation"),
            PPPlaylistItem(id: "4", name: "Host & Announcements", index: 4, type: "presentation"),
            PPPlaylistItem(id: "5", name: "Offering", index: 5, type: "presentation"),
            PPPlaylistItem(id: "6", name: "What A God", index: 6, type: "presentation"),
        ]
        itemNumbers = WeekSetup.match(songs: songs, items: playlistItems).mapValues { itemNumber($0) }
        versionId = "v"
        error = nil
        song = clock
            ? PrimeSong(versionId: "v", name: "Goodness of God", tempo: 126, sections: [], arrangement: [],
                        duration: 277.6)
            : PrimeSong(versionId: "v", name: "Goodness of God", tempo: 126, sections: arrangement,
                        arrangement: arrangement)
        connection = .connected("ProPresenter 7.16")
        let lines = [("Verse 1", "I love You, Lord"), ("Verse 1", "For Your mercy never fails me"),
                     ("Verse 1", "From the moment I wake up"), ("Verse 1", "With every breath I have"),
                     ("Chorus", "All my life You have been faithful"), ("Chorus", "And all my life You have been so, so good"),
                     ("Chorus", "With every breath that I am able"), ("Chorus", "I will sing of the goodness of God"),
                     ("Verse 2", "I love Your voice"), ("Verse 2", "You are my friend")]
        let bps = 126.0 / 60
        clicks = lines.enumerated().map { i, l in
            let beat = l.0 == "Verse 1" ? 6 + Double(i) * 8 : l.0 == "Chorus" ? 38 + Double(i - 4) * 8 : 70 + Double(i - 8) * 8
            return SlideClick(time: 2.4 + beat / bps, slide: i + 2, group: l.0, text: l.1)
        }
        presentationName = "Goodness of God"
        recordedSlides = [("Intro", "")] + lines.map { ($0.0, $0.1) } + [("Interlude", "")]
        recordingStartedAt = Date().addingTimeInterval(-41)
        // `swift run` launches a bare executable, which macOS treats as a background tool.
        NSApplication.shared.setActivationPolicy(.regular)
        for delay in [0.3, 1.0, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                NSApplication.shared.activate()
                NSApplication.shared.windows.first?.makeKeyAndOrderFront(nil)
            }
        }
        switch phase {
        case "recording": self.phase = .recording
        case "review":
            clicks[4].nudge = 0.5
            // Slide 8 clicked too soon, back to 7, then 8 again.
            let seven = clicks[5].time
            clicks.insert(SlideClick(time: seven + 1, slide: 8, group: "Chorus", text: lines[6].1), at: 6)
            clicks.insert(SlideClick(time: seven + 2, slide: 7, group: "Chorus", text: lines[5].1), at: 7)
            self.phase = .review
        case "timing", "timed", "tap", "offline":
            let deck = [DeckSlide(number: 1, group: "Intro", text: "")]
                + lines.enumerated().map { DeckSlide(number: $0 + 2, group: $1.0, text: $1.1) }
                + [DeckSlide(number: 12, group: "Interlude", text: "")]
            decks = ["v": deck]
            let sung = clicks
            clicks = []
            if phase != "timed" {
                connection = .failed("Can't reach ProPresenter")
                playlistItems = []
            }
            if phase == "timing" {
                let session = TimingSession(model: self, song: song!, artist: "Bethel Music")
                session.source = "screenshots"
                session.results = [
                    Video(id: "a", title: "Goodness of God (Official Lyric Video)", channel: "Bethel Music", duration: 88),
                    Video(id: "b", title: "Goodness of God (LIVE)", channel: "Bethel Music", duration: 297),
                ]
                session.recording = .video(session.results[0])
                timing = session
            } else if phase == "timed" {
                let placed = SungTiming.place(deck, heard: sung.flatMap { c in
                    c.text.split(separator: " ").enumerated().map { HeardWord(time: c.time + Double($0) * 0.4, text: String($1)) }
                }.filter { !$0.text.contains("friend") })
                review(timed: SungTiming.clicks(placed, duration: 88, lead: sungLeadSeconds), slides: deck)
            } else if phase == "tap" {
                startTapping()
                for _ in 0..<4 { tap() }
            }
        case "waiting": saveState = .waitingForPrime
        case "shift":
            clicks = []
            demoShiftPreview = ShiftPreview(songs: 3, cues: 118, pinned: 2,
                                            skipped: ["Goodness of God: recorded but not saved yet"])
            showShift = true
        case "edit":
            // Goodness of God already in Prime, with an instrumental turnaround after the chorus.
            let plan = CueEngine.plan(clicks: clicks, arrangement: arrangement, tempo: 126, leadSeconds: 0.5)
            savedCues = plan.cues.enumerated().map { i, c in
                SavedCue(id: "\(i)", velocity: c.slide, sectionId: c.sectionId, progress: c.progress)
            } + [SavedCue(id: "x", velocity: 12, sectionId: "3", progress: 0.9)]
            savedSlides = [("Intro", "")] + clicks.map { ($0.group, $0.text) } + [("Interlude", "")]
            songs[1] = SetlistSong(id: "v", name: "Goodness of God", versionName: "", lyricCues: 11, isActive: true)
            cueEdits = ["v": ["x": CueEdit(nudge: 1), "3": CueEdit(nudge: -0.5)]]
            clicks = []
        case "access":
            clicks = []
            askForDiskAccess = true
        case "update":
            clicks = []
            Updates.shared.newVersion = "0.3.5"
            Updates.shared.lastChecked = Date()
        case "saved":
            saveState = .saved("Saved 2 playlist cues and lyrics for 1 song. Open Prime, check the songs, "
                               + "then save them to the cloud.")
        default: clicks = []
        }
    }

    /// PCR_TRY=<Prime version id> PCR_SHOTS=a.png:b.png PCR_QUERY="song artist" runs Time from Recording on
    /// the real library with the best search result, and stops at the review screen. Nothing is saved.
    func tryTiming() {
        let env = ProcessInfo.processInfo.environment
        NSApplication.shared.setActivationPolicy(.regular)
        versionId = env["PCR_TRY"]
        openTiming()
        guard let session = timing else { print("TRY no song"); return }
        if let query = env["PCR_QUERY"] { session.query = query }
        print("TRY query:", session.query, "length:", session.length ?? 0)
        session.take((env["PCR_SHOTS"] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)) })
        session.search()
        Task {
            let begun = Date()
            while session.searching || session.readingSlides { try? await Task.sleep(for: .milliseconds(100)) }
            print("TRY \(session.slides.count) slides, missing \(session.missing), best:", session.results.first?.title ?? "-",
                  session.results.first.map(session.isSameLength) ?? false)
            if let best = session.results.first { session.recording = .video(best) }
            session.start { self.timing = nil }
            var last: TimingSession.Work?
            while session.work != nil {
                if case .listen(.listening)? = session.work {} else if last != session.work { print("TRY", session.work!) }
                last = session.work
                try? await Task.sleep(for: .milliseconds(50))
            }
            print(String(format: "TRY done in %.0fs:", Date().timeIntervalSince(begun)), phase, session.error ?? "no error",
                  "cues:", plan?.cues.count ?? 0, plan?.warnings ?? [])
            NSApplication.shared.activate()
        }
    }

    /// PCR_MOVE=<copy of a Prime database> moves saved cues both ways the app can (Shift Lyric Cues, and
    /// Earlier in Saved Cues then Save), checking that Prime's copy and the screen both follow. Quit Prime first.
    func tryMoving(copy: String) {
        guard !PrimeDB.primeIsRunning else { print("MOVE quit Prime first"); exit(1) }
        db = PrimeDB(url: URL(fileURLWithPath: copy), backupDir: FileManager.default.temporaryDirectory)
        var bad = 0
        func check(_ what: String, _ ok: Bool) { print("MOVE", ok ? "ok  " : "FAIL", what); if !ok { bad += 1 } }
        do {
            setlists = try db!.setlists()
            for list in setlists {
                setlistId = list.id
                for id in songs.filter({ $0.isMusic && $0.lyricCues > 0 }).map(\.id) {
                    versionId = id
                    func shown() -> [Double] { savedRows.filter { $0.time != nil }.map { $0.time! }.sorted() }
                    func stored() throws -> [Double] {
                        let song = try db!.song(versionId: id)
                        return try db!.cues(versionId: id, note: notes.lyric)
                            .compactMap { CueShift.seconds(sectionId: $0.sectionId, progress: $0.progress, in: song) }.sorted()
                    }
                    func moved(_ a: [Double], _ b: [Double], by s: Double) -> Bool {
                        a.count == b.count && !a.isEmpty && zip(a, b).allSatisfy { abs($1 - max($0 + s, 0)) < 0.02 }
                    }
                    let name = songs.first { $0.id == id }?.name ?? id
                    let before = try stored()
                    shiftLyrics(seconds: -0.5, adjustLead: false)
                    check("\(name): Shift moves the cues in Prime", moved(before, try stored(), by: -0.5))
                    check("\(name): Shift shows the new times", shown() == (try stored()))
                    let middle = try stored()
                    nudgeSaved(.all, by: -0.5)
                    save()
                    check("\(name): Earlier + Save moves the cues in Prime", moved(middle, try stored(), by: -0.5))
                    check("\(name): Earlier + Save shows the new times", shown() == (try stored()))
                }
            }
        } catch { check("\(error)", false) }
        print("MOVE done, \(bad) failed")
        exit(bad == 0 ? 0 : 1)
    }
}
#endif
