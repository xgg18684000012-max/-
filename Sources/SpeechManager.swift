import AVFoundation
import MediaPlayer

struct SpeechSegmentPayload: Codable {
    let lang: String // "zh" or "en"
    let text: String
}

struct SentencePayload: Codable {
    let text: String
    let segments: [SpeechSegmentPayload]
}

struct VoiceOption: Codable {
    let id: String
    let label: String
}

final class SpeechManager: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = SpeechManager()

    private let synthesizer = AVSpeechSynthesizer()
    private var sentences: [SentencePayload] = []
    private var currentDocName: String = ""
    private var currentSentenceIndex: Int = 0
    private var currentSegmentIndex: Int = 0
    private var status: String = "idle" // "idle" | "playing" | "paused"
    private var rate: Double = 1.0
    private var isSingleWordMode = false
    private var sessionToken: Int = 0
    private var sleepTimer: Timer?

    private let zhVoiceKey = "selected_zh_voice_id"
    private let enVoiceKey = "selected_en_voice_id"

    var onStateChange: ((_ status: String, _ currentIndex: Int, _ sleepEnded: Bool) -> Void)?

    private override init() {
        super.init()
        synthesizer.delegate = self
        setupAudioSession()
        setupRemoteCommands()
    }

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetooth, .allowBluetoothA2DP])
        try? session.setActive(true)
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.previousTrackCommand.isEnabled = true

        center.playCommand.addTarget { [weak self] _ in
            guard let self = self, !self.sentences.isEmpty else { return .commandFailed }
            self.playFrom(docName: self.currentDocName, index: self.currentSentenceIndex, rate: self.rate, sentences: self.sentences)
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            if self.status == "playing" {
                self.pause()
            } else if !self.sentences.isEmpty {
                self.playFrom(docName: self.currentDocName, index: self.currentSentenceIndex, rate: self.rate, sentences: self.sentences)
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self = self, !self.sentences.isEmpty else { return .commandFailed }
            let next = min(self.sentences.count - 1, self.currentSentenceIndex + 1)
            self.playFrom(docName: self.currentDocName, index: next, rate: self.rate, sentences: self.sentences)
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self = self, !self.sentences.isEmpty else { return .commandFailed }
            let prev = max(0, self.currentSentenceIndex - 1)
            self.playFrom(docName: self.currentDocName, index: prev, rate: self.rate, sentences: self.sentences)
            return .success
        }
    }

    // MARK: - 苹果系统语音列表（优先增强/优质版）

    func getAvailableVoices() -> (zh: [VoiceOption], en: [VoiceOption], selectedZh: String, selectedEn: String) {
        let all = AVSpeechSynthesisVoice.speechVoices()

        func sortVoices(_ list: [AVSpeechSynthesisVoice]) -> [AVSpeechSynthesisVoice] {
            return list.sorted { a, b in
                if a.quality.rawValue != b.quality.rawValue {
                    return a.quality.rawValue > b.quality.rawValue
                }
                return a.name < b.name
            }
        }

        func toOptions(_ list: [AVSpeechSynthesisVoice]) -> [VoiceOption] {
            return list.map { v in
                var tag = ""
                if #available(iOS 16.0, *), v.quality == .premium {
                    tag = " · 优质"
                } else if v.quality == .enhanced {
                    tag = " · 增强"
                }
                return VoiceOption(id: v.identifier, label: "\(v.name) (\(v.language)\(tag))")
            }
        }

        let zhList = sortVoices(all.filter { $0.language.lowercased().hasPrefix("zh") })
        let enList = sortVoices(all.filter { $0.language.lowercased().hasPrefix("en") })

        let savedZh = UserDefaults.standard.string(forKey: zhVoiceKey)
        let savedEn = UserDefaults.standard.string(forKey: enVoiceKey)

        let selectedZh = (savedZh != nil && zhList.contains(where: { $0.identifier == savedZh })) ? savedZh! : (zhList.first?.identifier ?? "")
        let selectedEn = (savedEn != nil && enList.contains(where: { $0.identifier == savedEn })) ? savedEn! : (enList.first?.identifier ?? "")

        return (toOptions(zhList), toOptions(enList), selectedZh, selectedEn)
    }

    func setVoices(zhId: String, enId: String) {
        if !zhId.isEmpty { UserDefaults.standard.set(zhId, forKey: zhVoiceKey) }
        if !enId.isEmpty { UserDefaults.standard.set(enId, forKey: enVoiceKey) }
        if status == "playing" {
            playFrom(docName: currentDocName, index: currentSentenceIndex, rate: rate, sentences: sentences)
        }
    }

    func setRate(_ newRate: Double) {
        self.rate = max(0.5, min(2.0, newRate))
        if status == "playing" {
            playFrom(docName: currentDocName, index: currentSentenceIndex, rate: self.rate, sentences: sentences)
        }
    }

    // MARK: - 播放控制

    func playFrom(docName: String, index: Int, rate: Double, sentences: [SentencePayload]) {
        guard !sentences.isEmpty else { return }
        setupAudioSession()
        sessionToken += 1
        isSingleWordMode = false
        synthesizer.stopSpeaking(at: .immediate)

        self.currentDocName = docName
        self.sentences = sentences
        self.rate = max(0.5, min(2.0, rate))
        self.currentSentenceIndex = max(0, min(index, sentences.count - 1))
        self.currentSegmentIndex = 0
        self.status = "playing"

        speakCurrentSegment()
    }

    func setSleepTimer(minutes: Int) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        guard minutes > 0 else { return }

        let seconds = TimeInterval(minutes * 60)
        DispatchQueue.main.async {
            self.sleepTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
                self?.handleSleepTimerExpired()
            }
        }
    }

    private func handleSleepTimerExpired() {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sessionToken += 1
        synthesizer.stopSpeaking(at: .immediate)
        status = "idle"
        updateNowPlaying(isPlaying: false)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        onStateChange?(status, currentSentenceIndex, true)
    }

    func pause() {
        sessionToken += 1
        synthesizer.stopSpeaking(at: .immediate)
        status = "paused"
        updateNowPlaying(isPlaying: false)
        onStateChange?(status, currentSentenceIndex, false)
    }

    func stop() {
        sessionToken += 1
        synthesizer.stopSpeaking(at: .immediate)
        status = "idle"
        currentSentenceIndex = 0
        currentSegmentIndex = 0
        updateNowPlaying(isPlaying: false)
        onStateChange?(status, currentSentenceIndex, false)
    }

    func speakSingleWord(_ word: String, rate: Double) {
        setupAudioSession()
        sessionToken += 1
        isSingleWordMode = true
        synthesizer.stopSpeaking(at: .immediate)

        let utterance = AVSpeechUtterance(string: word)
        utterance.voice = resolveVoice(lang: "en")
        utterance.rate = mapRate(rate)
        synthesizer.speak(utterance)
    }

    private func speakCurrentSegment() {
        guard status == "playing", currentSentenceIndex < sentences.count else {
            stop()
            return
        }

        StorageManager.shared.saveProgress(name: currentDocName, index: currentSentenceIndex)
        updateNowPlaying(isPlaying: true)
        onStateChange?(status, currentSentenceIndex, false)

        let segments = sentences[currentSentenceIndex].segments
        guard currentSegmentIndex < segments.count else {
            currentSentenceIndex += 1
            currentSegmentIndex = 0
            speakCurrentSegment()
            return
        }

        let seg = segments[currentSegmentIndex]
        let utterance = AVSpeechUtterance(string: seg.text)
        utterance.voice = resolveVoice(lang: seg.lang)
        utterance.rate = mapRate(rate)
        synthesizer.speak(utterance)
    }

    private func resolveVoice(lang: String) -> AVSpeechSynthesisVoice? {
        let voices = getAvailableVoices()
        let id = lang == "zh" ? voices.selectedZh : voices.selectedEn
        if !id.isEmpty, let matched = AVSpeechSynthesisVoice(identifier: id) {
            return matched
        }
        return AVSpeechSynthesisVoice(language: lang == "zh" ? "zh-CN" : "en-US")
    }

    private func mapRate(_ userRate: Double) -> Float {
        // AVSpeechUtteranceDefaultSpeechRate 约为 0.5
        let mapped = Float(0.5 * userRate)
        return max(AVSpeechUtteranceMinimumSpeechRate, min(AVSpeechUtteranceMaximumSpeechRate, mapped))
    }

    private func updateNowPlaying(isPlaying: Bool) {
        let preview = currentSentenceIndex < sentences.count ? sentences[currentSentenceIndex].text : ""
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: currentDocName.isEmpty ? "双语听力阅读" : currentDocName,
            MPMediaItemPropertyArtist: "第 \(currentSentenceIndex + 1) / \(max(1, sentences.count)) 句 · \(preview)",
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0.0,
        ]
    }

    // MARK: - AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if isSingleWordMode {
            isSingleWordMode = false
            return
        }
        guard status == "playing" else { return }

        let segments = sentences[currentSentenceIndex].segments
        if currentSegmentIndex + 1 < segments.count {
            currentSegmentIndex += 1
        } else {
            currentSentenceIndex += 1
            currentSegmentIndex = 0
        }
        speakCurrentSegment()
    }
}
