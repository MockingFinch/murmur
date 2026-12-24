@preconcurrency import AVFoundation
import Foundation
import Observation

/// Plays word and sentence pronunciation using Youdao Dictionary's public
/// `dictvoice` audio endpoint (matching Easydict's method — no API key needed),
/// with an in-memory LRU audio cache and automatic offline fallback to macOS's
/// `AVSpeechSynthesizer`.
@MainActor @Observable
final class PronunciationPlayer: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    enum Accent: String, Hashable {
        case us   // English (US) — Youdao type=2, le=en
        case uk   // English (UK) — Youdao type=1, le=en
        case zh   // Mandarin Chinese — Youdao type=2, le=zh

        var youdaoLang: String { self == .zh ? "zh" : "en" }
        var youdaoType: String { self == .uk ? "1" : "2" }
        var speechLocale: String {
            switch self {
            case .us: return "en-US"
            case .uk: return "en-GB"
            case .zh: return "zh-CN"
            }
        }
    }

    static let shared = PronunciationPlayer()

    /// Identifier of the speaker button currently loading or playing audio.
    private(set) var activeID: String?
    /// True while fetching audio bytes from Youdao before playback starts.
    private(set) var loadingID: String?

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    @ObservationIgnored private var playbackToken: UInt64 = 0
    @ObservationIgnored private let audioQueue = DispatchQueue(label: "local.murmur.pronunciation", qos: .userInitiated)
    @ObservationIgnored private var cache: [String: Data] = [:]
    @ObservationIgnored private var cacheOrder: [String] = []
    @ObservationIgnored private let maxCacheEntries = 60

    @ObservationIgnored private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()

    /// Builds Youdao Dictionary's `dictvoice` endpoint URL, clamping long
    /// passages to 500 characters (Youdao trims around 600 chars).
    nonisolated static func youdaoURL(for text: String, accent: Accent) -> URL? {
        let cleaned = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let clipped = cleaned.count > 500 ? String(cleaned.prefix(500)) : cleaned
        var comps = URLComponents(string: "https://dict.youdao.com/dictvoice")
        comps?.queryItems = [
            URLQueryItem(name: "audio", value: clipped),
            URLQueryItem(name: "le", value: accent.youdaoLang),
            URLQueryItem(name: "type", value: accent.youdaoType),
        ]
        return comps?.url
    }

    /// Toggles pronunciation for `id`: tapping the currently playing button stops it.
    func play(text: String, accent: Accent, id: String) {
        if activeID == id || loadingID == id {
            stop()
            return
        }
        stop()
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        let cacheKey = "\(accent.rawValue)|\(cleaned)"
        if let cached = cache[cacheKey] {
            touchCacheKey(cacheKey)
            startAudio(data: cached, id: id, fallbackText: cleaned, accent: accent)
            return
        }

        guard let url = Self.youdaoURL(for: cleaned, accent: accent) else {
            speakFallback(cleaned, accent: accent, id: id)
            return
        }

        loadingID = id
        activeID = id
        fetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                var request = URLRequest(url: url)
                request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)",
                                 forHTTPHeaderField: "User-Agent")
                request.setValue("https://dict.youdao.com/", forHTTPHeaderField: "Referer")
                let (data, response) = try await self.session.data(for: request)
                guard !Task.isCancelled else { return }
                let httpOK = (response as? HTTPURLResponse)?.statusCode == 200
                // Ensure the response looks like actual audio (not an empty or HTML error page).
                if httpOK, data.count > 256, !Self.looksLikeHTML(data) {
                    self.storeCache(data, for: cacheKey)
                    self.loadingID = nil
                    self.startAudio(data: data, id: id, fallbackText: cleaned, accent: accent)
                } else {
                    self.loadingID = nil
                    self.speakFallback(cleaned, accent: accent, id: id)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.loadingID = nil
                self.speakFallback(cleaned, accent: accent, id: id)
            }
        }
    }

    func stop() {
        playbackToken &+= 1
        fetchTask?.cancel()
        fetchTask = nil
        if let current = player {
            player = nil
            audioQueue.async { current.stop() }
        }
        if synthesizer?.isSpeaking == true {
            synthesizer?.stopSpeaking(at: .immediate)
        }
        loadingID = nil
        activeID = nil
    }

    private func startAudio(data: Data, id: String, fallbackText: String, accent: Accent) {
        playbackToken &+= 1
        let token = playbackToken
        activeID = id
        loadingID = nil

        audioQueue.async { [weak self] in
            var startedPlayer: AVAudioPlayer?
            for candidateUID in AudioOutputRouter.shared.mediaCandidates() {
                guard let p = try? AVAudioPlayer(data: data) else { break }
                p.volume = 0.92
                if let uid = candidateUID {
                    p.currentDevice = uid
                }
                let t0 = Date()
                let ok = p.play()
                let elapsed = Date().timeIntervalSince(t0)
                if !ok || elapsed > 1.5, let uid = candidateUID {
                    AudioOutputRouter.shared.markStalled(uid)
                    NSLog("Murmur: audio output '%@' stalled for pronunciation (ok=%d, %.2fs)", uid, ok ? 1 : 0, elapsed)
                }
                if ok {
                    startedPlayer = p
                    break
                }
            }

            Task { @MainActor [weak self] in
                guard let self else {
                    startedPlayer?.stop()
                    return
                }
                guard self.playbackToken == token else {
                    if let stale = startedPlayer {
                        self.audioQueue.async { stale.stop() }
                    }
                    return
                }
                if let startedPlayer {
                    startedPlayer.delegate = self
                    self.player = startedPlayer
                    if !startedPlayer.isPlaying {
                        self.player = nil
                        self.activeID = nil
                    }
                } else {
                    self.speakFallback(fallbackText, accent: accent, id: id)
                }
            }
        }
    }

    private func speakFallback(_ text: String, accent: Accent, id: String) {
        let synth = synthesizer ?? {
            let s = AVSpeechSynthesizer()
            s.delegate = self
            synthesizer = s
            return s
        }()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: accent.speechLocale)
        utterance.volume = 0.85
        activeID = id
        loadingID = nil
        synth.speak(utterance)
    }

    private func storeCache(_ data: Data, for key: String) {
        cache[key] = data
        touchCacheKey(key)
        while cacheOrder.count > maxCacheEntries {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    private func touchCacheKey(_ key: String) {
        if let idx = cacheOrder.firstIndex(of: key) { cacheOrder.remove(at: idx) }
        cacheOrder.append(key)
    }

    private static func looksLikeHTML(_ data: Data) -> Bool {
        guard let prefix = String(data: data.prefix(64), encoding: .utf8)?.lowercased() else { return false }
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("<!doctype") || trimmed.hasPrefix("<html")
    }

    // MARK: Delegates

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.player = nil
            self.activeID = nil
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.player = nil
            self.activeID = nil
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.synthesizer === synthesizer else { return }
            self.activeID = nil
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.synthesizer === synthesizer else { return }
            self.activeID = nil
        }
    }
}
