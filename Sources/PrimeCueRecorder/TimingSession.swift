import AppKit
import CueCore
import CueListen
import Observation
import UniformTypeIdentifiers

/// Slides read from screenshots or ProPresenter, kept per song so they're there next time.
enum DeckStore {
    private struct Entry: Codable { var number: Int; var group: String; var text: String }
    private static let file = Storage.folder.appendingPathComponent("slides.json")

    static func load() -> [String: [DeckSlide]] {
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([String: [Entry]].self, from: data) else { return [:] }
        return saved.mapValues { $0.map { DeckSlide(number: $0.number, group: $0.group, text: $0.text) } }
    }

    static func save(_ decks: [String: [DeckSlide]]) {
        let entries = decks.mapValues { $0.map { Entry(number: $0.number, group: $0.group, text: $0.text) } }
        try? FileManager.default.createDirectory(at: Storage.folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }
}

/// What the Time from Recording sheet is working on: a recording, the slides, and timing them.
@MainActor @Observable
final class TimingSession: Identifiable {
    enum Recording: Equatable { case video(Video), file(URL) }
    enum Work: Equatable { case model(Double), download, listen(Listener.Step) }

    let model: AppModel
    let song: PrimeSong
    var query: String
    var results: [Video] = []
    var searching = false
    var recording: Recording?
    var slides: [DeckSlide]
    /// "ProPresenter", "screenshots"…
    var source: String?
    var readingSlides = false
    var work: Work?
    var error: String?

    private var task: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?

    init(model: AppModel, song: PrimeSong, artist: String?) {
        self.model = model
        self.song = song
        // "Abide (Christmas Version)" is a Prime title; the first artist is enough to find it.
        query = [song.name, artist?.split(separator: ",").first.map(String.init)].compactMap { $0 }.joined(separator: " ")
        slides = model.decks[song.versionId] ?? []
        if !slides.isEmpty { source = "last time" }
        if let live = model.savedSlides, !live.isEmpty { useProPresenter(live) }
    }

    /// How long the song is in Prime, to spot the same version among search results.
    var length: Double? {
        song.hasSections && song.tempo > 0 ? song.sections.reduce(0) { $0 + $1.beats } * 60 / song.tempo : song.duration
    }

    func isSameLength(_ video: Video) -> Bool {
        guard let length, let duration = video.duration else { return false }
        return abs(length - duration) <= 2.5
    }

    var missing: [Int] { SlideScreenshots.missing(in: slides) }
    var canStart: Bool { recording != nil && slides.contains { !$0.isBlank } && work == nil && !readingSlides }

    // MARK: Recording

    func search() {
        searchTask?.cancel()
        searching = true
        error = nil
        searchTask = Task {
            do {
                let found = try await YouTube.search(query)
                guard !Task.isCancelled else { return }
                // The same length as Prime's version is the best sign of the same recording.
                results = found.filter(isSameLength) + found.filter { !isSameLength($0) }
                if results.isEmpty { error = "Nothing found. Try the song's name with the artist." }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            searching = false
        }
    }

    // MARK: Slides

    func useProPresenter(_ live: [(group: String, text: String)]) {
        slides = live.enumerated().map { DeckSlide(number: $0.offset + 1, group: $0.element.group, text: $0.element.text) }
        source = "ProPresenter"
    }

    func readScreenshots(_ load: @escaping @Sendable () async throws -> [DeckSlide]) {
        readingSlides = true
        error = nil
        Task {
            defer { readingSlides = false }
            do {
                let found = try await load()
                guard !found.isEmpty else {
                    error = "No slides found in that picture. Show ProPresenter's slide grid with the colored bars and "
                        + "slide numbers under the slides, and take the screenshot of that."
                    return
                }
                // More screenshots of the same presentation add to what's there.
                var merged = source == "screenshots" ? Dictionary(slides.map { ($0.number, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
                for s in found where merged[s.number].map({ $0.text.count < s.text.count }) ?? true { merged[s.number] = s }
                slides = merged.values.sorted { $0.number < $1.number }
                source = "screenshots"
            } catch { self.error = error.localizedDescription }
        }
    }

    /// Files dropped on the sheet or picked: pictures are slides, anything with sound is the recording.
    func take(_ urls: [URL]) {
        let pictures = urls.filter { type(of: $0)?.conforms(to: .image) == true }
        let sounds = urls.filter { type(of: $0)?.conforms(to: .audiovisualContent) == true }
        if let sound = sounds.first { recording = .file(sound); error = nil }
        if !pictures.isEmpty { readScreenshots { try await SlideScreenshots.read(pictures) } }
        if pictures.isEmpty && sounds.isEmpty { error = "Drop an audio or video file, or screenshots of the slides." }
    }

    private func type(of url: URL) -> UTType? {
        (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? UTType(filenameExtension: url.pathExtension)
    }

    func paste() {
        let board = NSPasteboard.general
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty { take(files); return }
        let images = (board.readObjects(forClasses: [NSImage.self]) as? [NSImage] ?? [])
            .compactMap { $0.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        guard !images.isEmpty else { error = "There's no picture on the clipboard."; return }
        readScreenshots { try await SlideScreenshots.read(images: images) }
    }

    func addSlide(after slide: DeckSlide?) {
        let i = slide.flatMap { s in slides.firstIndex { $0.id == s.id } }.map { $0 + 1 } ?? slides.count
        let number = i > 0 ? slides[i - 1].number + 1 : 1
        // Only make room when the number is taken, so a gap gets filled.
        if slides[i...].first?.number == number { for k in i..<slides.count { slides[k].number += 1 } }
        slides.insert(DeckSlide(number: number, group: i > 0 ? slides[i - 1].group : "", text: ""), at: i)
    }

    func removeSlide(_ slide: DeckSlide) {
        guard let i = slides.firstIndex(where: { $0.id == slide.id }) else { return }
        slides.remove(at: i)
        for k in i..<slides.count { slides[k].number -= 1 }
    }

    func keepSlides() {
        guard !slides.isEmpty else { return }
        model.decks[song.versionId] = slides
    }

    // MARK: Timing

    func start(_ done: @escaping () -> Void) {
        guard canStart, let recording else { return }
        keepSlides()
        error = nil
        work = SpeechModel.installed == nil ? .model(0) : .download
        let (slides, song) = (slides, song)
        task = Task {
            var temporary: URL?
            defer {
                if let temporary { try? FileManager.default.removeItem(at: temporary.deletingLastPathComponent()) }
                work = nil
            }
            do {
                let speech = try await SpeechModel.install { f in Task { @MainActor in self.advance(.model(f)) } }
                let file: URL
                switch recording {
                case .file(let url): file = url
                case .video(let video):
                    work = .download
                    file = try await YouTube.audio(of: video)
                    temporary = file
                }
                work = .listen(.loading)
                let stems = try model.stems(of: song)
                let heard = try await Task.detached(priority: .userInitiated) {
                    // Task.detached doesn't pass cancellation on by itself; the handler below does.
                    try await Listener.words(in: file, stems: stems.instruments, vocals: stems.vocals, model: speech) { step in
                        Task { @MainActor in self.advance(.listen(step)) }
                    }
                }.cancellableValue
                try Task.checkCancellation()
                let played = SungTiming.arranged(heard, song: song)
                let placed = SungTiming.place(slides, heard: played)
                guard placed.contains(where: { $0.heard >= 0.34 }) else { throw ListenError.noVocals }
                var sections: [(type: String, start: Double)] = []
                var start = 0.0
                for s in song.arrangement where s.beats > 0 {
                    sections.append((s.type, start))
                    start += s.beats * 60 / song.tempo
                }
                let duration = song.hasSections ? start : song.duration ?? 0
                let clicks = SungTiming.clicks(placed, duration: duration, lead: model.sungLeadSeconds, sections: sections)
                done()
                model.review(timed: clicks, slides: slides)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    /// Progress comes in from other threads and can arrive late or out of order.
    private func advance(_ next: Work) {
        switch (work, next) {
        case (.model(let a)?, .model(let b)) where b >= a: work = next
        case (.listen(.listening(let a))?, .listen(.listening(let b))): if b >= a { work = next }
        case (.listen?, .listen): work = next
        default: break
        }
    }

    func cancel() {
        task?.cancel()
        searchTask?.cancel()
    }
}

extension Task where Failure == Error {
    /// The result of an unstructured task, cancelling it when the waiting task is cancelled.
    var cancellableValue: Success {
        get async throws {
            try await withTaskCancellationHandler { try await value } onCancel: { cancel() }
        }
    }
}
