import AVFoundation
import Foundation
import UIKit
#if canImport(Speech)
import Speech
#endif
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Diagnostic only: measures whether on-device ad detection is practical on this phone.
/// Transcribes the current episode with Apple's on-device speech recognizer, then asks the
/// on-device language model about one short stretch of it, and reports how long each step took.
/// Nothing it finds is used for playback.
@MainActor
final class AdDetectionSpeedTest: ObservableObject {
    @Published private(set) var lines: [String] = []
    @Published private(set) var isRunning = false
    /// 0…1 through the episode's audio while transcribing.
    @Published private(set) var progress: Double?

    private var task: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var backgroundedAt: Date?
    private var progressAtBackground: Double?
    private var backgroundNotes: [String] = []

    var report: String { lines.joined(separator: "\n") }

    func run(episode: Episode, files: AnalysisFileProviding) {
        guard !isRunning else { return }
        lines = []
        backgroundNotes = []
        progress = nil
        isRunning = true
        watchBackground()

        log("LevelCast ad-detection speed test")
        log("Device: \(Self.deviceModel()), iOS \(UIDevice.current.systemVersion)")
        log("Episode: \(episode.title)")

        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await files.withAnalysisFile(for: episode) { url in
                    try await self.measure(fileURL: url)
                }
            } catch is CancellationError {
                self.log("Stopped.")
            } catch {
                self.log("FAILED: \(error.localizedDescription) [\(String(describing: error))]")
            }
            self.finish()
        }
    }

    func cancel() {
        task?.cancel()
    }

    // MARK: Steps

    private func measure(fileURL: URL) async throws {
        #if canImport(Speech) && canImport(FoundationModels)
        guard #available(iOS 26, *) else {
            log("Needs iOS 26 or later.")
            return
        }
        let file = try AVAudioFile(forReading: fileURL)
        let audioSeconds = Double(file.length) / file.processingFormat.sampleRate
        log("Audio: \(TimeFormat.clock(audioSeconds)) (\(Int(file.processingFormat.sampleRate)) Hz)")

        let transcript = try await transcribe(file: file, audioSeconds: audioSeconds)
        try Task.checkCancellation()
        await askModel(transcript: transcript)
        #else
        log("This build has no Speech / FoundationModels support.")
        #endif
    }

    #if canImport(Speech) && canImport(FoundationModels)
    struct Phrase {
        let start: Double
        let end: Double
        let text: String
    }

    @available(iOS 26, *)
    private func transcribe(file: AVAudioFile, audioSeconds: Double) async throws -> [Phrase] {
        log("Speech transcriber available on this device: \(SpeechTranscriber.isAvailable)")
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            log("English (US) transcription is not supported here.")
            return []
        }
        let transcriber = SpeechTranscriber(locale: locale,
                                            transcriptionOptions: [],
                                            reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])

        var clock = Date()
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            log("Downloading the speech model…")
            try await request.downloadAndInstall()
            log("Speech model download: \(Self.seconds(since: clock))")
        } else {
            log("Speech model: already installed")
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        clock = Date()
        log("Transcribing…")

        // Collect results while the analyzer works through the file.
        let collector = Task { () -> (phrases: [Phrase], timedRuns: Int, words: Int) in
            var phrases: [Phrase] = []
            var timedRuns = 0
            var words = 0
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                let start = result.range.start.seconds
                let end = result.range.end.seconds
                phrases.append(Phrase(start: start.isFinite ? start : 0, end: end.isFinite ? end : 0, text: text))
                words += text.split(whereSeparator: \.isWhitespace).count
                for run in result.text.runs where run.audioTimeRange != nil { timedRuns += 1 }
                if end.isFinite, audioSeconds > 0 {
                    let fraction = min(1, end / audioSeconds)
                    await MainActor.run { self.progress = fraction }
                }
            }
            return (phrases, timedRuns, words)
        }

        do {
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
        } catch {
            collector.cancel()
            throw error
        }
        let (phrases, timedRuns, words) = try await withTaskCancellationHandler {
            try await collector.value
        } onCancel: {
            collector.cancel()
        }

        let elapsed = Date().timeIntervalSince(clock)
        log("Transcription: \(Self.format(elapsed)) for \(TimeFormat.clock(audioSeconds)) of audio"
            + (elapsed > 0 ? String(format: " → %.0f× real time", audioSeconds / elapsed) : ""))
        log("Phrases: \(phrases.count), words: \(words), timed pieces: \(timedRuns)"
            + (timedRuns > 0 ? String(format: " (≈%.1f words per timestamp)", Double(words) / Double(timedRuns)) : ""))
        if let first = phrases.first(where: { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }) {
            log("First phrase [\(TimeFormat.clock(first.start))]: \(first.text.prefix(120))")
        }

        let hits = phrases.filter { Self.looksLikeAdRead($0.text) }
        log("Ad-phrase matches: \(hits.count)" + hits.prefix(6).map { "\n  • \(TimeFormat.clock($0.start)) \($0.text.prefix(80))" }.joined())
        return phrases
    }

    @available(iOS 26, *)
    private func askModel(transcript: [Phrase]) async {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            log("On-device AI model: available")
        case .unavailable(let reason):
            log("On-device AI model: unavailable (\(String(describing: reason)))")
            return
        }
        guard !transcript.isEmpty else { return }

        // About three minutes of transcript around the first likely ad read (or the start).
        let anchor = transcript.first(where: { Self.looksLikeAdRead($0.text) })?.start ?? transcript[0].start
        let window = transcript.filter { $0.end >= anchor - 60 && $0.start <= anchor + 120 }
        let chunk = window.map { "[\(TimeFormat.clock($0.start))] \($0.text)" }.joined(separator: "\n")
        let wordCount = chunk.split(whereSeparator: \.isWhitespace).count

        let session = LanguageModelSession(instructions: """
            You find advertisements and sponsor reads in podcast transcripts. Each line starts with \
            its time. Reply with one line per ad: START_TIME - END_TIME: advertiser. If there is no ad, reply NONE.
            """)
        let clock = Date()
        do {
            let response = try await session.respond(to: chunk)
            log("AI check of \(TimeFormat.clock(window.first?.start ?? 0))–\(TimeFormat.clock(window.last?.end ?? 0)) (\(wordCount) words): \(Self.format(Date().timeIntervalSince(clock)))")
            log("AI answer: \(response.content.prefix(400))")
        } catch {
            log("AI check failed after \(Self.format(Date().timeIntervalSince(clock))): \(String(describing: error))")
        }
    }
    #endif

    // MARK: Background tracking

    private func watchBackground() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.backgroundedAt = Date()
                    self?.progressAtBackground = self?.progress
                }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.returnedToForeground() }
            }
        ]
    }

    private func returnedToForeground() {
        guard let since = backgroundedAt else { return }
        backgroundedAt = nil
        let before = progressAtBackground ?? 0
        let after = progress ?? 0
        let note = String(format: "In background %@: progress %.0f%% → %.0f%%",
                          Self.format(Date().timeIntervalSince(since)), before * 100, after * 100)
        backgroundNotes.append(note)
        log(note)
    }

    private func finish() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if backgroundNotes.isEmpty { log("Background: not tested (the app stayed open)") }
        isRunning = false
        task = nil
    }

    // MARK: Helpers

    private func log(_ line: String) {
        lines.append(line)
    }

    nonisolated static func looksLikeAdRead(_ text: String) -> Bool {
        let t = text.lowercased()
        let cues = ["promo code", "use code", "brought to you by", "sponsored by", "our sponsor",
                    "dot com slash", ".com/", "free trial", "percent off", "% off", "first order",
                    "this episode is supported", "support for this", "visit "]
        return cues.contains { t.contains($0) }
    }

    nonisolated static func format(_ seconds: TimeInterval) -> String {
        seconds < 60 ? String(format: "%.1f s", seconds) : TimeFormat.clock(seconds)
    }

    nonisolated static func seconds(since date: Date) -> String {
        format(Date().timeIntervalSince(date))
    }

    nonisolated static func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
