import CryptoKit
import Foundation

/// Where this app keeps what it downloads.
public enum Storage {
    public static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Prime Cue Recorder")

    static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 4 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Downloads to `destination`, keeping it only if its checksum is right.
    static func download(_ url: URL, to destination: URL, sha256 expected: String,
                         progress: @escaping @Sendable (Double) -> Void) async throws {
        let watcher = Watcher(progress)
        let (temporary, response) = try await URLSession.shared.download(from: url, delegate: watcher)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, try sha256(temporary) == expected else {
            throw DownloadError.damaged
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    private final class Watcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let report: @Sendable (Double) -> Void
        var observation: NSKeyValueObservation?
        init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            let report = report
            observation = task.progress.observe(\.fractionCompleted) { progress, _ in report(progress.fractionCompleted) }
        }
    }
}

public enum DownloadError: LocalizedError {
    case damaged, youTube(String)

    public var errorDescription: String? {
        switch self {
        case .damaged: "The download didn't arrive complete. Check the internet connection and try again."
        case .youTube(let why): "YouTube: \(why)"
        }
    }
}

/// The speech model that listens to the recording (whisper large-v3-turbo). Downloaded once.
public enum SpeechModel {
    static let name = "ggml-large-v3-turbo-q5_0.bin"
    static let bytes = 574_041_195
    static let checksum = "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"
    static let source = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(name)")!
    public static let size = "574 MB"

    /// The downloaded model, or the copy the prime-midi-cues skill uses.
    public static var installed: URL? {
        [Storage.folder.appendingPathComponent(name),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/whisper.cpp/\(name)")]
            .first { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int) == bytes }
    }

    public static func install(progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if let installed { return installed }
        let destination = Storage.folder.appendingPathComponent(name)
        try await Storage.download(source, to: destination, sha256: checksum, progress: progress)
        return destination
    }
}

public struct Video: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let channel: String
    public let duration: Double?

    public init(id: String, title: String, channel: String, duration: Double?) {
        self.id = id; self.title = title; self.channel = channel; self.duration = duration
    }

    public var url: URL { URL(string: "https://www.youtube.com/watch?v=\(id)")! }
}

/// Finds a song on YouTube and fetches its sound, with yt-dlp: the copy already on this Mac, or
/// one downloaded from its releases. YouTube changes often, so when a copy stops working the
/// newest one is fetched and tried once more.
public enum YouTube {
    static let own = Storage.folder.appendingPathComponent("yt-dlp")
    static let releases = "https://github.com/yt-dlp/yt-dlp/releases/latest/download/"

    /// A Homebrew copy starts much faster, so it's used until it has failed once.
    private static let preferOwn = "ownYouTubeTool"

    static var tool: URL? {
        let brewed = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"].map { URL(fileURLWithPath: $0) }
        return (UserDefaults.standard.bool(forKey: preferOwn) ? [own] + brewed : brewed + [own])
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func installTool() async throws -> URL {
        let (sums, _) = try await URLSession.shared.data(from: URL(string: releases + "SHA2-256SUMS")!)
        guard let line = String(decoding: sums, as: UTF8.self).split(separator: "\n").first(where: { $0.hasSuffix(" yt-dlp_macos") }),
              let checksum = line.split(separator: " ").first else { throw DownloadError.damaged }
        try await Storage.download(URL(string: releases + "yt-dlp_macos")!, to: own, sha256: String(checksum)) { _ in }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: own.path)
        return own
    }

    /// Runs yt-dlp, refreshing it once if it fails.
    private static func run(_ arguments: [String]) async throws -> Data {
        var fresh = false
        var program: URL
        if let tool { program = tool } else { program = try await installTool(); fresh = true }
        while true {
            let (status, output, errors) = try await launch(program, ["--ignore-config", "--no-warnings"] + arguments)
            if status == 0 {
                if fresh { UserDefaults.standard.set(true, forKey: preferOwn) }
                return output
            }
            try Task.checkCancellation()
            guard !fresh else {
                let why = errors.split(separator: "\n").last { $0.hasPrefix("ERROR") }
                    .map { $0.replacingOccurrences(of: #"^ERROR: (\[[^\]]*\] )?"#, with: "", options: .regularExpression) }
                throw DownloadError.youTube(why ?? "it didn't answer. Download the audio yourself and drop the file here.")
            }
            program = try await installTool()
            fresh = true
        }
    }

    private static func launch(_ program: URL, _ arguments: [String]) async throws -> (Int32, Data, String) {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        // Apps don't get the shell's PATH; yt-dlp looks for a JavaScript runtime there.
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        process.environment = environment
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        return try await withTaskCancellationHandler {
            try process.run()
            // Both pipes are drained while it runs, or a full one would stop it.
            async let output = Task.detached { out.fileHandleForReading.readDataToEndOfFile() }.value
            async let errors = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }.value
            let result = await (output, errors)
            process.waitUntilExit()
            return (process.terminationStatus, result.0, String(decoding: result.1, as: UTF8.self))
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    /// Videos for a search, or the one video when given its link.
    public static func search(_ text: String) async throws -> [Video] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let target = videoId(query).map { "https://www.youtube.com/watch?v=\($0)" } ?? "ytsearch12:\(query)"
        let data = try await run(["--flat-playlist", "--no-playlist", "-J", "--", target])
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return (json["entries"] as? [[String: Any]] ?? [json]).compactMap(video)
    }

    static func video(_ entry: [String: Any]) -> Video? {
        guard let id = entry["id"] as? String, id.count == 11 else { return nil }
        return Video(id: id, title: entry["title"] as? String ?? "Untitled",
                     channel: entry["channel"] as? String ?? entry["uploader"] as? String ?? "",
                     duration: (entry["duration"] as? NSNumber)?.doubleValue)
    }

    /// The video id in a YouTube link.
    static func videoId(_ text: String) -> String? {
        guard let url = URLComponents(string: text), let host = url.host?.lowercased(),
              host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com") else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        let id = url.queryItems?.first { $0.name == "v" }?.value
            ?? (host == "youtu.be" ? parts.first : ["shorts", "live", "embed"].contains(parts.first ?? "") ? parts.dropFirst().first : nil)
        guard let id, id.wholeMatch(of: #/[A-Za-z0-9_-]{11}/#) != nil else { return nil }
        return id
    }

    /// Downloads a video's sound to a temporary file, in a format macOS reads without ffmpeg.
    public static func audio(of video: Video) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PrimeCueRecorder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try await run(["--no-playlist", "-f", "bestaudio[ext=m4a]/best[ext=mp4]", "-o", folder.path + "/audio.%(ext)s",
                           "--", video.url.absoluteString])
        guard let file = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first(where: { ["m4a", "mp4"].contains($0.pathExtension) }) else {
            throw DownloadError.youTube("the video has no sound this Mac can read.")
        }
        return file
    }
}
