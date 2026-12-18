import Accelerate
import CueCore
import Foundation
import whisper

/// Finds when each word of a song is sung, from a recording of it.
public enum Listener {
    public enum Step: Equatable, Sendable {
        case loading, aligning, isolating, listening(Double)

        public var title: String {
            switch self {
            case .loading: "Reading the audio…"
            case .aligning: "Lining the recording up with Prime…"
            case .isolating: "Separating the vocal…"
            case .listening: "Listening to the words…"
            }
        }
    }

    /// Words in seconds from the start of the song in Prime. `stems` are the song's instrument
    /// stems, `vocals` its vocal stems (often only backing vocals).
    public static func words(in recording: URL, stems: [URL], vocals: [URL], model: URL,
                             progress: @escaping @Sendable (Step) -> Void) async throws -> [HeardWord] {
        progress(.loading)
        guard !stems.isEmpty else { throw ListenError.noStems }
        let ref = try await Audio.load(recording)
        func loadAll(_ urls: [URL]) async throws -> [[Float]] {
            try await withThrowingTaskGroup(of: (Int, [Float]).self) { group in
                for (i, url) in urls.enumerated() { group.addTask { (i, try await Audio.load(url)) } }
                var all = [[Float]](repeating: [], count: urls.count)
                for try await (i, x) in group { all[i] = x }
                return all
            }
        }
        var instruments = try await loadAll(stems)
        var voices = try await loadAll(vocals)
        let length = (instruments + voices).map(\.count).max() ?? 0
        instruments = instruments.map { Audio.fit($0, length) }
        voices = voices.map { Audio.fit($0, length) }

        progress(.aligning)
        let mix = (instruments + voices).reduce([Float](repeating: 0, count: length)) { vDSP.add($0, $1) }
        let offset = try Vocals.align(ref, with: mix)
        let lined = offset >= 0 ? Array(ref.dropFirst(offset)) : [Float](repeating: 0, count: -offset) + ref

        progress(.isolating)
        // Silent stems only make the fit less stable.
        let audible = instruments.filter { Audio.peak($0[...]) > 0.001 }
        var vocal = try Vocals.isolate(Audio.fit(lined, length), removing: audible)
        let peak = Audio.peak(vocal[...])
        if peak > 0 { vocal = vDSP.multiply(0.9 / peak, vocal) }
        return try transcribe(vocal, model: model) { progress(.listening($0)) }
    }

    /// whisper's word times (from its attention, "DTW") come out this much after the word starts.
    static let late = 0.6

    /// Overlapping 25-second windows, so a misheard stretch can't throw off the rest of the song
    /// and no word is cut in half; each overlap is split down the middle.
    static func transcribe(_ audio: [Float], model: URL, progress: (Double) -> Void) throws -> [HeardWord] {
        whisper_log_set({ _, _, _ in }, nil)
        var options = whisper_context_default_params()
        options.use_gpu = true
        options.flash_attn = false      // word times need the full attention
        options.dtw_token_timestamps = true
        options.dtw_aheads_preset = WHISPER_AHEADS_LARGE_V3_TURBO
        guard let context = whisper_init_from_file_with_params(model.path, options) else {
            throw ListenError.model("the speech model couldn't be opened.")
        }
        defer { whisper_free(context) }

        let window = 25, hop = 19, half = Double(window - hop) / 2
        let seconds = audio.count / Audio.rate
        let starts = Array(stride(from: 0, to: max(1, seconds - (window - hop)), by: hop))
        var words: [HeardWord] = []
        for (w, start) in starts.enumerated() {
            try Task.checkCancellation()
            progress(Double(w) / Double(starts.count))
            let part = Array(audio[start * Audio.rate..<min(audio.count, (start + window) * Audio.rate)])
            guard Audio.peak(part[...]) > 0.02 else { continue }    // whisper makes words up from silence
            var params = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
            params.beam_search.beam_size = 5
            params.n_threads = 4
            params.no_context = true
            params.print_progress = false
            params.print_realtime = false
            params.print_timestamps = false
            params.token_timestamps = true
            let status = "en".withCString { language in
                params.language = language
                return whisper_full(context, params, part, Int32(part.count))
            }
            guard status == 0 else { throw ListenError.model("the speech model stopped (\(status)).") }
            let low = w > 0 ? Double(start) + half : 0
            let high = w + 1 < starts.count ? Double(start + hop) + half : .infinity
            for word in readWords(context) {
                let time = Double(start) + word.time
                if time >= low && time < high { words.append(HeardWord(time: max(0, time - late), text: word.text)) }
            }
        }
        progress(1)
        return words.sorted { $0.time < $1.time }
    }

    private static func readWords(_ context: OpaquePointer) -> [HeardWord] {
        var words: [(time: Double, bytes: [UInt8])] = []
        let endOfText = whisper_token_eot(context)
        for s in 0..<whisper_full_n_segments(context) {
            for t in 0..<whisper_full_n_tokens(context, s) {
                let token = whisper_full_get_token_data(context, s, t)
                guard token.id < endOfText, token.t_dtw >= 0,
                      let text = whisper_full_get_token_text(context, s, t) else { continue }
                // Tokens are pieces of words; a new word starts with a space. A character can be
                // split over tokens, so pieces are joined as bytes.
                let bytes = Array(UnsafeBufferPointer(start: text, count: strlen(text))).map(UInt8.init(bitPattern:))
                if bytes.first == 0x20 || words.isEmpty {
                    words.append((Double(token.t_dtw) / 100, bytes))
                } else {
                    words[words.count - 1].bytes += bytes
                }
            }
        }
        return words.map {
            HeardWord(time: $0.time, text: String(decoding: $0.bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces))
        }
    }
}
