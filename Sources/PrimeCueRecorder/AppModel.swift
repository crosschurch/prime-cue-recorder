import AppKit
import CueCore
import Observation

@MainActor @Observable
final class AppModel {
    enum Phase: Equatable { case ready, recording, review }
    enum Connection: Equatable { case unknown, checking, connected(String), failed(String) }
    enum SaveState: Equatable { case idle, waitingForPrime, saved(String) }

    /// What the weekly setup will do to a song's playlist-item cue.
    enum PlaylistStatus: Equatable {
        case noItem             // nothing matched in the ProPresenter playlist
        case correct(Int)
        case willSet(Int)
        case custom([Int])      // several playlist cues (a medley); left alone
    }

    var phase = Phase.ready { didSet { updateBusy() } }
    var connection = Connection.unknown
    var saveState = SaveState.idle { didSet { updateBusy() } }
    var error: String?
    /// Showing the Full Disk Access onboarding; Prime's library isn't read until it's done.
    var askForDiskAccess = false

    // Settings
    var ppHost: String { didSet { defaults.set(ppHost, forKey: "ppHost") } }
    var ppPort: String { didSet { defaults.set(ppPort, forKey: "ppPort") } }
    var leadSeconds: Double { didSet { defaults.set(leadSeconds, forKey: "leadSeconds") } }
    /// For slides timed from a recording: how long before it's sung a line shows.
    var sungLeadSeconds: Double { didSet { defaults.set(sungLeadSeconds, forKey: "sungLeadSeconds") } }
    var notes: CueNotes {
        didSet {
            defaults.set(try? JSONEncoder().encode(notes), forKey: "notes")
            if notes != oldValue { loadSongs() }
        }
    }
    var countHeaders: Bool { didSet { defaults.set(countHeaders, forKey: "countHeaders"); rematch() } }

    // Prime
    var setlists: [Setlist] = []
    var songs: [SetlistSong] = []
    var setlistId: String? { didSet { if setlistId != oldValue { loadSongs() } } }
    var versionId: String? { didSet { if versionId != oldValue { loadSong() } } }
    var song: PrimeSong?

    // ProPresenter playlist
    var playlists: [PPPlaylist] = []
    var playlistId: String? { didSet { if playlistId != oldValue { Task { await loadPlaylistItems() } } } }
    var playlistItems: [PPPlaylistItem] = []
    /// Prime version id -> playlist item number. Starts from title matching; editable per song.
    var itemNumbers: [String: Int] = [:] {
        didSet { if itemNumbers[versionId ?? ""] != oldValue[versionId ?? ""] { Task { await loadSlides() } } }
    }
    /// Item numbers typed in because ProPresenter isn't reachable, for songs its playlist didn't match.
    private var typedItems: [String: Int] = [:]
    /// Songs the user chose to leave without a playlist cue this week.
    var skipPlaylistCue: Set<String> = []

    // Recording
    var clicks: [SlideClick] = []
    var presentationName: String?
    /// The recorded presentation's slides, for renumbering or adding a slide on the review screen.
    var recordedSlides: [(group: String, text: String)]?
    private(set) var otherPresentationClicks = 0
    /// Slides being tapped through in this app, when ProPresenter isn't reachable.
    private(set) var tapping: [DeckSlide]?
    /// Slides read from screenshots or ProPresenter, by Prime version id.
    var decks: [String: [DeckSlide]] = DeckStore.load() { didSet { DeckStore.save(decks) } }
    var timing: TimingSession?
    var recordingStartedAt: Date?
    /// Songs without sections: where the first recorded slide lands, in seconds into the song.
    /// nil keeps the recorded timing (Record and Play pressed together).
    var firstSlideAt: Double?
    /// Recorded lyric cues waiting to be saved, by Prime version id.
    var pendingLyrics: [String: CuePlan] = [:]

    // Saved lyric cues of the selected song, for moving them
    var savedCues: [SavedCue] = []
    /// The song's slides in ProPresenter, by slide number - 1; nil until read (needs the playlist item).
    var savedSlides: [(group: String, text: String)]?
    /// Edits waiting to be saved: Prime version id -> cue id -> edit.
    var cueEdits: [String: [String: CueEdit]] = [:]
    var showShift = false
    #if DEBUG
    var demoShiftPreview: ShiftPreview?
    #endif

    private let defaults = UserDefaults.standard
    var db: PrimeDB?
    private var recordTask: Task<Void, Never>?
    private var waitTask: Task<Void, Never>?

    init() {
        ppHost = defaults.string(forKey: "ppHost") ?? "127.0.0.1"
        ppPort = defaults.string(forKey: "ppPort") ?? ""
        leadSeconds = defaults.object(forKey: "leadSeconds") as? Double ?? 0.5
        sungLeadSeconds = defaults.object(forKey: "sungLeadSeconds") as? Double ?? 1.5
        notes = (defaults.data(forKey: "notes")).flatMap { try? JSONDecoder().decode(CueNotes.self, from: $0) } ?? CueNotes()
        countHeaders = defaults.object(forKey: "countHeaders") as? Bool ?? true
        #if DEBUG
        if ProcessInfo.processInfo.environment["PCR_TRY"] != nil { loadLibrary(); tryTiming(); return }
        if let copy = ProcessInfo.processInfo.environment["PCR_MOVE"] { tryMoving(copy: copy); return }
        if let demo = ProcessInfo.processInfo.environment["PCR_DEMO"] { loadDemo(demo); return }
        #endif
        if DiskAccess.granted || defaults.bool(forKey: "skippedDiskAccess") {
            loadLibrary()
        } else {
            askForDiskAccess = true
        }
        Task { await keepConnected() }
    }

    /// ProPresenter may open after this app, or be slow to answer at launch: keep trying until it answers.
    private func keepConnected() async {
        while true {
            switch connection {
            case .unknown, .failed: if !ppPort.isEmpty && phase != .recording { await connect(quietly: true) }
            default: break
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// Skipping is remembered: macOS's own prompt asks every launch after that, and Settings can turn it on.
    func finishDiskAccess(skipped: Bool) {
        if skipped { defaults.set(true, forKey: "skippedDiskAccess") }
        askForDiskAccess = false
        loadLibrary()
    }

    var plan: CuePlan? {
        guard let song, !clicks.isEmpty else { return nil }
        if isTimed { return CueEngine.planExact(clicks: clicks, song: song, leadSeconds: sungLeadSeconds) }
        if song.hasSections {
            return CueEngine.plan(clicks: clicks, arrangement: song.arrangement, tempo: song.tempo,
                                  leadSeconds: leadSeconds)
        }
        guard let duration = song.duration else { return nil }
        return CueEngine.planByTime(clicks: clicks, duration: duration, firstSlideAt: firstSlideAt,
                                    leadSeconds: leadSeconds)
    }

    /// The slides on the review screen were timed from a recording, not clicked.
    var isTimed: Bool { clicks.contains(where: \.isExact) }

    /// Where the first slide lands in the song, as the review screen shows it.
    var firstSlideTime: Double {
        get { firstSlideAt ?? CueEngine.deslip(clicks).first?.time ?? 0 }
        set { firstSlideAt = max(0, newValue) }
    }

    // MARK: Week overview

    func playlistStatus(_ song: SetlistSong) -> PlaylistStatus {
        if song.playlistCues.count > 1 { return .custom(song.playlistCues) }
        guard !skipPlaylistCue.contains(song.id), let n = itemNumbers[song.id] else { return .noItem }
        return song.playlistCues == [n] ? .correct(n) : .willSet(n)
    }

    func item(number: Int) -> PPPlaylistItem? {
        playlistItems.first { itemNumber($0) == number }
    }

    func itemNumber(_ item: PPPlaylistItem) -> Int {
        countHeaders ? item.number : playlistItems.filter { $0.type != "header" && $0.index <= item.index }.count
    }

    var playlistChanges: [SetlistSong] {
        songs.filter { if case .willSet = playlistStatus($0) { true } else { false } }
    }

    var changeCount: Int { playlistChanges.count + pendingLyrics.count + editedSongs.count }

    /// Songs with saved cues moved but not written yet (a new recording replaces them instead).
    var editedSongs: [String] {
        cueEdits.filter { $0.value.values.contains { !$0.isEmpty } && pendingLyrics[$0.key] == nil }.map(\.key)
    }

    var nextSongNeedingLyrics: SetlistSong? {
        let order = songs.filter { $0.needsLyrics && pendingLyrics[$0.id] == nil }
        let current = songs.firstIndex { $0.id == versionId } ?? -1
        return order.first { s in (songs.firstIndex { $0.id == s.id } ?? 0) > current } ?? order.first
    }

    // MARK: Prime library

    func loadLibrary() {
        do {
            let db = try PrimeDB.locate()
            try db.checkSchema()
            self.db = db
            setlists = try db.setlists()
            if setlistId == nil || !setlists.contains(where: { $0.id == setlistId }) {
                setlistId = setlists.first?.id
            } else {
                loadSongs()
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    fileprivate func loadSongs() {
        guard let db, let setlistId else { songs = []; return }
        do {
            let selected = versionId
            songs = try db.songs(setlistId: setlistId, notes: notes)
            rematch()
            versionId = songs.contains { $0.id == selected } ? selected
                : (songs.first { $0.needsLyrics } ?? songs.first)?.id
            // The same song can have new cue positions (a shift, a save, edits in Prime).
            if versionId == selected { loadSong() }
        } catch { self.error = error.localizedDescription }
    }

    private func loadSong() {
        savedSlides = nil
        if let deck = versionId.flatMap({ decks[$0] }) { savedSlides = Self.byNumber(deck) }
        guard let db, let versionId else { song = nil; savedCues = []; return }
        do {
            song = try db.song(versionId: versionId)
            savedCues = try db.cues(versionId: versionId, note: notes.lyric)
        } catch { self.error = error.localizedDescription }
        Task { await loadSlides() }
    }

    /// Reads the selected song's presentation from ProPresenter, through its playlist item, so
    /// saved cues (which only know their slide number) can show their words.
    func loadSlides() async {
        guard let client, let versionId, let n = itemNumbers[versionId],
              let item = item(number: n), let uuid = item.presentationId else { return }
        let presentation = try? await client.presentation(uuid: uuid, arrangement: item.arrangementId)
        if self.versionId == versionId, let presentation { savedSlides = presentation.slides }
    }

    // MARK: Editing saved lyric cues

    struct SavedRow: Identifiable {
        let id: String
        let slide: Int
        let group: String       // ProPresenter group, else Prime's section
        let text: String?       // nil when ProPresenter isn't connected
        let time: Double?       // where it fires now
        let edit: CueEdit
        let newTime: Double?    // where it will fire once saved
        let stopped: Bool       // can't move as far as asked, see CueShift
    }

    var savedRows: [SavedRow] {
        guard let song else { return [] }
        let edits = cueEdits[song.versionId] ?? [:]
        let types = Dictionary(song.sections.map { ($0.id, $0.type) }, uniquingKeysWith: { a, _ in a })
        return (savedCues + edits.values.compactMap(\.added)).map { cue in
            let edit = edits[cue.id] ?? CueEdit()
            let number = edit.slide ?? cue.velocity
            let slide = savedSlides.flatMap { $0.indices.contains(number - 1) ? $0[number - 1] : nil }
            let base = CueShift.seconds(sectionId: cue.sectionId, progress: cue.progress, in: song)
            let move = edit.offset + edit.nudge
            var newTime = base
            var stopped = false
            if move != 0 {
                let result = CueShift.shift([cue], in: song, by: move)
                stopped = result.pinned > 0
                newTime = result.moves[cue.id].flatMap { CueShift.seconds(sectionId: $0.sectionId, progress: $0.progress, in: song) } ?? base
            }
            return SavedRow(id: cue.id, slide: number,
                            group: slide?.group ?? types[cue.sectionId].map(prettySection) ?? "",
                            text: slide?.text, time: edit.added == nil ? base : nil, edit: edit, newTime: newTime, stopped: stopped)
        }
        .sorted { ($0.newTime ?? 0, $0.slide) < ($1.newTime ?? 0, $1.slide) }
    }

    private func editSaved(_ cueId: String, _ change: (inout CueEdit) -> Void) {
        guard let versionId = song?.versionId else { return }
        var edit = cueEdits[versionId]?[cueId] ?? CueEdit()
        change(&edit)
        cueEdits[versionId, default: [:]][cueId] = edit.isEmpty ? nil : edit
    }

    func nudgeSaved(_ cueIds: [String], by seconds: Double) {
        for id in cueIds { editSaved(id) { $0.nudge = (($0.nudge + seconds) * 100).rounded() / 100 } }
    }

    func nudgeSaved(_ group: CueGroup, by seconds: Double) {
        nudgeSaved(savedRows.filter { !$0.edit.removed && group.contains(group: $0.group, text: $0.text ?? "-") }
            .map(\.id), by: seconds)
    }

    /// One cue's move back to zero, or every edit to the song.
    func resetSaved(_ cueId: String? = nil) {
        guard let versionId = song?.versionId else { return }
        if let cueId { editSaved(cueId) { $0.nudge = 0 } } else { cueEdits[versionId] = nil }
    }

    func setSavedSlide(_ cueId: String, to slide: Int) {
        let original = (savedCues + (cueEdits[song?.versionId ?? ""]?.values.compactMap(\.added) ?? []))
            .first { $0.id == cueId }?.velocity
        editSaved(cueId) { $0.slide = slide == original ? nil : slide }
    }

    /// Removes a saved cue when saving, or takes it back; a cue added here just goes.
    func toggleRemoveSaved(_ cueId: String) {
        guard let versionId = song?.versionId else { return }
        if cueEdits[versionId]?[cueId]?.added != nil { cueEdits[versionId]?[cueId] = nil; return }
        editSaved(cueId) { $0.removed.toggle() }
    }

    /// Adds a cue for the next slide halfway to the following cue (2 s later if it's the last).
    /// Returns its id, to select it.
    @discardableResult
    func addSaved(after cueId: String) -> String? {
        let rows = savedRows.filter { !$0.edit.removed }
        guard let i = rows.firstIndex(where: { $0.id == cueId }), let time = rows[i].newTime,
              let base = (savedCues + (cueEdits[song?.versionId ?? ""]?.values.compactMap(\.added) ?? []))
                .first(where: { $0.id == cueId }) else { return nil }
        let gap = i + 1 < rows.count ? ((rows[i + 1].newTime ?? time + 4) - time) / 2 : 2
        let id = "new-" + UUID().uuidString
        let source = cueEdits[song?.versionId ?? ""]?[cueId]
        editSaved(id) {
            $0.added = SavedCue(id: id, velocity: rows[i].slide + 1, sectionId: base.sectionId, progress: base.progress)
            $0.offset = (source?.offset ?? 0) + (source?.nudge ?? 0) + (gap * 100).rounded() / 100
        }
        return id
    }

    /// Recorded slides in `group`, moved together on the review screen.
    func nudge(_ group: CueGroup, by seconds: Double) {
        for i in clicks.indices where group.contains(group: clicks[i].group, text: clicks[i].text) {
            nudge(click: i, by: seconds)
        }
    }

    // MARK: ProPresenter

    private var client: ProPresenterClient? {
        Int(ppPort).flatMap { ProPresenterClient(host: ppHost, port: $0) }
    }

    /// `quietly` keeps the badge as it is while retrying in the background.
    func connect(quietly: Bool = false) async {
        guard let client else { connection = .failed("Enter ProPresenter's network port."); return }
        if !quietly || connection == .unknown { connection = .checking }
        do {
            connection = .connected(try await client.version())
            playlists = (try? await client.playlists()) ?? []
            let current = await client.currentPlaylistId()
            if let current, playlists.contains(where: { $0.id == current }) {
                playlistId = current
            } else if playlistId == nil {
                playlistId = playlists.first?.id
            }
            await loadPlaylistItems()
        } catch {
            connection = .failed("Can't reach ProPresenter at \(ppHost):\(ppPort). "
                                 + "Is Network turned on in ProPresenter's settings?")
        }
    }

    func loadPlaylistItems() async {
        guard let client, let playlistId else { return }
        do {
            playlistItems = try await client.playlistItems(id: playlistId)
            rematch()
        } catch {
            self.error = "Couldn't read that playlist from ProPresenter."
        }
    }

    private func rematch() {
        itemNumbers = WeekSetup.match(songs: songs, items: playlistItems).mapValues { itemNumber($0) }
            .merging(typedItems) { matched, _ in matched }
        skipPlaylistCue = []
    }

    /// Sets a song's playlist item by number, without ProPresenter's playlist to pick from.
    func typeItem(_ number: Int?, for versionId: String) {
        typedItems[versionId] = number
        itemNumbers[versionId] = number
        skipPlaylistCue.remove(versionId)
    }

    // MARK: Timing from a recording

    func openTiming() {
        guard let song else { return }
        timing = TimingSession(model: self, song: song, artist: db?.artist(versionId: song.versionId))
    }

    func stems(of song: PrimeSong) throws -> (instruments: [URL], vocals: [URL]) {
        guard let db else { throw PrimeError.notFound("Prime's library isn't open.") }
        return try db.stems(versionId: song.versionId)
    }

    func review(timed: [SlideClick], slides: [DeckSlide]) {
        clicks = timed
        presentationName = nil
        recordedSlides = Self.byNumber(slides)
        saveState = .idle
        error = nil
        phase = .review
    }

    /// Slides by number - 1, how the rest of the app looks them up.
    private static func byNumber(_ deck: [DeckSlide]) -> [(group: String, text: String)] {
        let slides = Dictionary(deck.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a })
        return (1...max(deck.map(\.number).max() ?? 1, 1)).map { (slides[$0]?.group ?? "", slides[$0]?.text ?? "") }
    }

    // MARK: Tapping through slides here

    func startTapping() {
        guard let song, let deck = decks[song.versionId], !deck.isEmpty else { return }
        clicks = []
        firstSlideAt = nil
        presentationName = nil
        recordedSlides = Self.byNumber(deck)
        otherPresentationClicks = 0
        error = nil
        saveState = .idle
        tapping = deck
        recordingStartedAt = Date()
        phase = .recording
    }

    /// The slide the next tap shows.
    var nextTap: DeckSlide? {
        guard let tapping, clicks.count < tapping.count else { return nil }
        return tapping[clicks.count]
    }

    func tap() {
        guard let next = nextTap, let start = recordingStartedAt else { return }
        clicks.append(SlideClick(time: Date().timeIntervalSince(start), slide: next.number, group: next.group, text: next.text))
    }

    func untap() {
        if tapping != nil, !clicks.isEmpty { clicks.removeLast() }
    }

    // MARK: Recording

    func startRecording() {
        guard let client else { connection = .failed("Enter ProPresenter's network port."); return }
        clicks = []
        firstSlideAt = nil
        presentationName = nil
        recordedSlides = nil
        otherPresentationClicks = 0
        error = nil
        saveState = .idle
        phase = .recording
        recordingStartedAt = Date()
        let start = ContinuousClock.now
        recordTask = Task {
            var last: PPSlideIndex?
            var primed = false
            var presentations: [String: PPPresentation] = [:]
            var failures = 0
            var presentationId: String?
            while !Task.isCancelled {
                do {
                    let current = try await client.slideIndex()
                    let elapsed = start.duration(to: .now)
                    let time = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                    failures = 0
                    // The slide already showing when Record was pressed isn't a click.
                    if primed, let current, current != last {
                        if presentations[current.uuid] == nil {
                            let arrangement = playlistItems.first { $0.presentationId == current.uuid }?.arrangementId
                            presentations[current.uuid] = try await client.presentation(
                                uuid: current.uuid, arrangement: arrangement)
                        }
                        if presentationId == nil {
                            presentationId = current.uuid
                            presentationName = current.name
                            recordedSlides = presentations[current.uuid]?.slides
                        }
                        if current.uuid == presentationId {
                            let slides = presentations[current.uuid]?.slides ?? []
                            let slide = slides.indices.contains(current.index) ? slides[current.index] : ("", "")
                            clicks.append(SlideClick(time: time, slide: current.index + 1,
                                                     group: slide.0, text: slide.1))
                        } else {
                            otherPresentationClicks += 1
                        }
                    }
                    last = current
                    primed = true
                } catch {
                    failures += 1
                    if failures > 30 {
                        self.error = "Lost the connection to ProPresenter. Recording stopped."
                        stopRecording()
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    func stopRecording() {
        recordTask?.cancel()
        recordTask = nil
        tapping = nil
        phase = clicks.isEmpty ? .ready : .review
    }

    /// Takes a recorded slide out, or puts it back (also one left out as taken back).
    func toggleRemove(click: Int) {
        guard clicks.indices.contains(click) else { return }
        if clicks[click].removed { clicks[click].removed = false; return }
        if !CueEngine.cleaned(clicks).kept.contains(click) { clicks[click].edited = true; return }
        clicks[click].removed = true
    }

    /// Changes which slide a recorded click fires, with its words when the slides are known.
    func setSlide(click: Int, to slide: Int) {
        guard clicks.indices.contains(click), slide >= 1 else { return }
        clicks[click].slide = slide
        clicks[click].edited = true
        if let s = recordedSlides, s.indices.contains(slide - 1) {
            clicks[click].group = s[slide - 1].group
            clicks[click].text = s[slide - 1].text
        }
    }

    /// Adds the next slide halfway to the following click (2 s later if it's the last). Returns its index.
    @discardableResult
    func addClick(after click: Int) -> Int? {
        guard clicks.indices.contains(click) else { return nil }
        let base = clicks[click]
        let next = clicks[(click + 1)...].first { !$0.removed }
        let time = next.map { (base.time + $0.time) / 2 } ?? base.time + 2
        let number = base.slide + 1
        let slide = recordedSlides.flatMap { $0.indices.contains(number - 1) ? $0[number - 1] : nil }
        var added = SlideClick(time: time, slide: number, group: slide?.group ?? base.group, text: slide?.text ?? "")
        added.nudge = base.nudge
        added.edited = true
        clicks.insert(added, at: click + 1)
        return click + 1
    }

    /// Moves one recorded slide's cue later (> 0) or earlier, e.g. an Interlude clicked too soon.
    func nudge(click: Int, by seconds: Double) {
        guard clicks.indices.contains(click) else { return }
        clicks[click].nudge = ((clicks[click].nudge + seconds) * 100).rounded() / 100
    }

    func resetNudge(click: Int) {
        guard clicks.indices.contains(click) else { return }
        clicks[click].nudge = 0
    }

    func discard() {
        clicks = []
        phase = .ready
    }

    /// Keeps the reviewed cues for the next save and moves on to the next song without lyrics.
    func keep() {
        guard let song, let plan else { return }
        pendingLyrics[song.versionId] = plan
        clicks = []
        phase = .ready
        if let next = nextSongNeedingLyrics { versionId = next.id }
    }

    func forget(_ versionId: String) {
        pendingLyrics[versionId] = nil
    }

    private func updateBusy() {
        Updates.shared.busy = phase == .recording || saveState == .waitingForPrime
    }

    // MARK: Saving

    func save() {
        guard changeCount > 0 else { return }
        whenPrimeIsClosed { $0.write() }
    }

    /// Prime overwrites its database when it quits, so writes wait until it's closed.
    private func whenPrimeIsClosed(_ action: @escaping (AppModel) -> Void) {
        if PrimeDB.primeIsRunning {
            saveState = .waitingForPrime
            waitTask = Task {
                while PrimeDB.primeIsRunning && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                if !Task.isCancelled { action(self) }
            }
        } else {
            action(self)
        }
    }

    // MARK: Shifting saved lyric cues

    struct ShiftPreview {
        var moves: [String: [String: (sectionId: String, progress: Double)]] = [:]
        var songs = 0
        var cues = 0
        var pinned = 0
        var skipped: [String] = []  // "Song name: reason"
    }

    /// What shifting this week's saved lyric cues by `seconds` (< 0 is earlier) would do, read fresh
    /// from Prime. Songs with a recording that isn't saved yet are left out: saving it replaces
    /// their cues anyway.
    func shiftPreview(seconds: Double) -> ShiftPreview {
        var preview = ShiftPreview()
        #if DEBUG
        if let demo = demoShiftPreview { return demo }
        #endif
        guard let db else { return preview }
        for entry in songs where entry.isMusic && entry.lyricCues > 0 {
            if pendingLyrics[entry.id] != nil {
                preview.skipped.append("\(entry.name): recorded but not saved yet")
                continue
            }
            do {
                let song = try db.song(versionId: entry.id)
                let result = CueShift.shift(try db.cues(versionId: entry.id, note: notes.lyric), in: song, by: seconds)
                if let reason = result.skipped {
                    preview.skipped.append("\(entry.name): \(reason)")
                    continue
                }
                guard !result.moves.isEmpty else { continue }
                preview.moves[entry.id] = result.moves
                preview.songs += 1
                preview.cues += result.moves.count
                preview.pinned += result.pinned
            } catch {
                preview.skipped.append("\(entry.name): \(error.localizedDescription)")
            }
        }
        return preview
    }

    /// Moves every saved lyric cue in this week's songs (or one song) by `seconds`; playlist
    /// item cues stay put. `adjustLead` also moves new recordings by the same amount.
    func shiftLyrics(seconds: Double, adjustLead: Bool) {
        whenPrimeIsClosed { model in
            guard let db = model.db else { model.saveState = .idle; return }
            let preview = model.shiftPreview(seconds: seconds)
            do {
                if !preview.moves.isEmpty { try db.move(preview.moves, lyricNote: model.notes.lyric) }
                if adjustLead { model.leadSeconds = min(max(model.leadSeconds - seconds, 0), 3) }
                model.loadSongs()
                let amount = String(format: "%g second%@ %@", abs(seconds), abs(seconds) == 1 ? "" : "s",
                                    seconds < 0 ? "earlier" : "later")
                model.saveState = .saved(preview.moves.isEmpty
                    ? "No lyric cues needed moving."
                    : "Moved \(preview.cues) lyric cue\(preview.cues == 1 ? "" : "s") in \(preview.songs) "
                      + "song\(preview.songs == 1 ? "" : "s") \(amount). Open Prime, check them, then save "
                      + "them to the cloud.")
            } catch {
                model.error = error.localizedDescription
                model.saveState = .idle
            }
        }
    }

    func cancelSave() {
        waitTask?.cancel()
        saveState = .idle
    }

    func quitPrime() {
        NSRunningApplication.runningApplications(withBundleIdentifier: PrimeDB.bundleID).forEach { $0.terminate() }
    }

    func openPrime() {
        saveState = .idle
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: PrimeDB.bundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    private func write() {
        guard let db else { saveState = .idle; return }
        do {
            var writes: [CueWrite] = []
            for s in playlistChanges {
                guard case .willSet(let n) = playlistStatus(s) else { continue }
                let pos = WeekSetup.playlistCuePosition(arrangement: try db.song(versionId: s.id).arrangement)
                writes.append(CueWrite(versionId: s.id, note: notes.playlist, channel: notes.channel,
                                       cues: [(n, pos.sectionId, pos.progress)]))
            }
            for (id, plan) in pendingLyrics {
                writes.append(CueWrite(versionId: id, note: notes.lyric, channel: notes.channel,
                                       cues: plan.cues.sorted { $0.slide < $1.slide }
                                           .map { ($0.slide, $0.sectionId, $0.progress) }))
            }
            if !writes.isEmpty { try db.write(writes, lyricNote: notes.lyric) }
            var changes: [String: CueChanges] = [:]
            for id in editedSongs {
                let song = try db.song(versionId: id)
                let saved = Dictionary(try db.cues(versionId: id, note: notes.lyric).map { ($0.id, $0) },
                                       uniquingKeysWith: { a, _ in a })
                var change = CueChanges()
                change.channel = notes.channel
                for (cueId, edit) in cueEdits[id] ?? [:] {
                    if let added = edit.added {
                        let move = edit.offset + edit.nudge
                        let at = CueShift.shift([added], in: song, by: move).moves[added.id]
                            ?? (added.sectionId, added.progress)
                        change.added.append((edit.slide ?? added.velocity, at.sectionId, at.progress))
                        continue
                    }
                    guard let cue = saved[cueId] else { continue }
                    if edit.removed { change.removed.insert(cueId); continue }
                    if edit.nudge != 0, let moved = CueShift.shift([cue], in: song, by: edit.nudge).moves[cueId] {
                        change.moves[cueId] = moved
                    }
                    if let slide = edit.slide { change.velocities[cueId] = slide }
                }
                if !change.isEmpty { changes[id] = change }
            }
            if !changes.isEmpty { try db.edit(changes, lyricNote: notes.lyric) }
            let playlistCount = playlistChanges.count
            let lyricSongs = pendingLyrics.count
            let movedSongs = changes.count
            pendingLyrics = [:]
            cueEdits = [:]
            loadSongs()
            var parts: [String] = []
            if playlistCount > 0 { parts.append("\(playlistCount) playlist cue\(playlistCount == 1 ? "" : "s")") }
            if lyricSongs > 0 { parts.append("lyrics for \(lyricSongs) song\(lyricSongs == 1 ? "" : "s")") }
            if movedSongs > 0 { parts.append("changed cues in \(movedSongs) song\(movedSongs == 1 ? "" : "s")") }
            saveState = .saved("Saved " + parts.joined(separator: " and ")
                               + ". Open Prime, check the songs, then save them to the cloud.")
        } catch {
            self.error = error.localizedDescription
            saveState = .idle
        }
    }
}

/// "verse_1" -> "Verse 1"
func prettySection(_ type: String) -> String {
    type.replacingOccurrences(of: "_", with: " ").capitalized
}

/// A change to a saved lyric cue, waiting for Save to Prime.
struct CueEdit: Equatable {
    /// Seconds to move it; > 0 is later.
    var nudge = 0.0
    /// A new slide number.
    var slide: Int?
    var removed = false
    /// A cue added here, placed at this position plus `offset` (and `nudge`) seconds.
    var added: SavedCue?
    var offset = 0.0

    var isEmpty: Bool { nudge == 0 && slide == nil && !removed && added == nil }
}
