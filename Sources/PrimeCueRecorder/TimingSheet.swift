import CueCore
import CueListen
import SwiftUI
import UniformTypeIdentifiers

/// Times a song's slides from a recording of it: find or drop the recording, check the slides, go.
struct TimingSheet: View {
    @Bindable var session: TimingSession
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var isTarget = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Time from Recording").font(.title2.weight(.semibold))
                Text("The app listens for when each line of \(session.song.name) is sung and places its slide just before.")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                RecordingColumn(session: session, pick: { picking = true }).frame(width: 400)
                Divider()
                SlidesColumn(session: session, pick: { picking = true })
            }
            .disabled(session.work != nil)
            Divider()
            footer.padding(16)
        }
        .frame(width: 880, height: 620)
        .overlay {
            if isTarget {
                RoundedRectangle(cornerRadius: 12).strokeBorder(.tint, lineWidth: 3).padding(4).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard session.work == nil else { return false }
            session.take(urls.filter(\.isFileURL))
            return true
        } isTargeted: { isTarget = $0 }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.audiovisualContent, .image], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { session.take(urls) }
        }
        .interactiveDismissDisabled(session.work != nil)
        .onDisappear { session.keepSlides(); session.cancel() }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let work = session.work {
                progress(work)
            } else if let error = session.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if SpeechModel.installed == nil {
                Text("The first time, this downloads a \(SpeechModel.size) speech model. Everything is worked out on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button(session.work == nil ? "Close" : "Stop", role: .cancel) {
                if session.work == nil { dismiss() } else { session.cancel() }
            }
            .keyboardShortcut(.cancelAction)
            Button("Find the Timing") { session.start { dismiss() } }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!session.canStart)
        }
        .controlSize(.large)
    }

    @ViewBuilder private func progress(_ work: TimingSession.Work) -> some View {
        switch work {
        case .model(let f):
            ProgressView(value: f) { Text("Downloading the speech model (\(SpeechModel.size), once)…") }.frame(maxWidth: 360)
        case .download:
            ProgressView().controlSize(.small)
            Text("Getting the recording…")
        case .listen(.listening(let f)):
            ProgressView(value: f) { Text(Listener.Step.listening(f).title) }.frame(maxWidth: 360)
        case .listen(let step):
            ProgressView().controlSize(.small)
            Text(step.title)
        }
    }
}

private struct RecordingColumn: View {
    @Bindable var session: TimingSession
    let pick: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Recording", systemImage: "waveform").font(.headline)
            Text("The same recording as Prime's, like the album version or its lyric video. Live versions usually don't match.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Song and artist, or a YouTube link", text: $session.query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { session.search() }
                Button("Search") { session.search() }.disabled(session.searching)
            }
            if case .file(let url) = session.recording {
                HStack {
                    Image(systemName: "waveform.circle.fill").foregroundStyle(.tint)
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Remove", systemImage: "xmark.circle.fill") { session.recording = nil }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
                .padding(10)
                .background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            }
            if session.searching {
                HStack { ProgressView().controlSize(.small); Text("Searching YouTube…").foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if session.results.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.doc").font(.largeTitle).foregroundStyle(.secondary)
                    Text("Search YouTube, or drop an audio or video file here").foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Choose File…", action: pick)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) { ForEach(session.results) { row($0) } }
                }
                Button("Choose a File Instead…", action: pick).buttonStyle(.link)
            }
        }
        .padding(18)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func row(_ video: Video) -> some View {
        let chosen = session.recording == .video(video)
        return Button { session.recording = .video(video) } label: {
            HStack(spacing: 10) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(chosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(video.title).lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        Text(video.channel).lineLimit(1)
                        if let d = video.duration { Text("· " + clock(d, tenths: false)).monospacedDigit() }
                        if session.isSameLength(video) { Text("· Same length as Prime").foregroundStyle(.green) }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .contentShape(Rectangle())
            .background(chosen ? AnyShapeStyle(.tint.opacity(0.1)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }
}

private struct SlidesColumn: View {
    @Bindable var session: TimingSession
    let pick: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Slides", systemImage: "rectangle.grid.2x2").font(.headline)
                Spacer()
                if session.readingSlides { ProgressView().controlSize(.small) }
                if !session.slides.isEmpty {
                    Text("\(session.slides.count) from \(session.source ?? "you")").foregroundStyle(.secondary)
                    Button("Clear") { session.slides = []; session.source = nil }.buttonStyle(.link)
                }
            }
            if session.slides.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled").font(.largeTitle).foregroundStyle(.secondary)
                    Text("ProPresenter isn't connected, or this song has no playlist item. Drop screenshots of its slide grid "
                         + "here instead, with the slide numbers showing. Use as many as it takes to show every slide.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 340)
                    HStack {
                        Button("Choose Screenshots…", action: pick)
                        Button("Paste") { session.paste() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if !session.missing.isEmpty {
                    Label("Missing slide \(session.missing.map(String.init).joined(separator: ", ")). Add another screenshot or type them in.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($session.slides) { $slide in
                            DeckRow(slide: $slide, add: { session.addSlide(after: slide) }, remove: { session.removeSlide(slide) })
                            Divider()
                        }
                    }
                }
                HStack {
                    Text("Click a slide's words to correct them. Small misreadings are fine.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Screenshots…", action: pick).buttonStyle(.link)
                    Button("Paste") { session.paste() }.buttonStyle(.link)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct DeckRow: View {
    @Binding var slide: DeckSlide
    let add: () -> Void
    let remove: () -> Void
    @State private var isEditing = false
    @FocusState private var isFocused: Bool

    /// Plain text until it's clicked: a list full of growing text fields sends SwiftUI into layout loops.
    @ViewBuilder private var words: some View {
        if isEditing {
            TextField("Blank", text: $slide.text, axis: .vertical).textFieldStyle(.plain)
                .focused($isFocused)
                .onAppear { isFocused = true }
                .onChange(of: isFocused) { if !isFocused { isEditing = false } }
        } else {
            Text(slide.text.isEmpty ? "Blank" : slide.text)
                .foregroundStyle(slide.text.isEmpty ? .tertiary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { isEditing = true }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Edit this slide's words")
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(slide.number)").font(.callout.weight(.semibold)).monospacedDigit().frame(minWidth: 26)
                .padding(.vertical, 2).background(.tint.opacity(0.18), in: Capsule())
            words
            TextField("Group", text: $slide.group).textFieldStyle(.plain).font(.caption).foregroundStyle(.secondary)
                .frame(width: 80)
        }
        .padding(.vertical, 5)
        .contextMenu {
            Button("Add Slide After", action: add)
            Button("Remove Slide", role: .destructive, action: remove)
        }
    }
}
