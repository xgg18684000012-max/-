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

final class SpeechManager: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = SpeechManager()

    private let synthesizer = AVSpeechSynthesizer()
    private var edgeAudioPlayer: AVAudioPlayer?
    private var keepAlivePlayer: AVAudioPlayer?
    private var sentences: [SentencePayload] = []
    private var currentDocName: String = ""
    private var currentSentenceIndex: Int = 0
    private var currentSegmentIndex: Int = 0
    private var status: String = "idle" // "idle" | "playing" | "paused"
    private var rate: Double = 1.0
    private var isSingleWordMode = false
    private var sessionToken: Int = 0
    private var sleepTimer: Timer?

    // 使用 v2 key，升级后默认优先启用微软 Edge 神经网络语音，同时保留全部苹果本地语音可切换
    private let zhVoiceKey = "selected_zh_voice_id_v2"
    private let enVoiceKey = "selected_en_voice_id_v2"

    var onStateChange: ((_ status: String, _ currentIndex: Int, _ sleepEnded: Bool) -> Void)?

    private override init() {
        super.init()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
        setupAudioSession()
        setupRemoteCommands()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
    }

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // .playback 默认已支持蓝牙耳机输出；不能传 .allowBluetooth/.allowBluetoothA2DP（否则抛 OSStatus -50）
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
        } catch {
            try? session.setCategory(.playback)
            try? session.setActive(true)
        }
    }

    // 播放期间循环播放 1 秒纯静音 PCM，防止锁屏切句或网络请求间隙被 iOS 挂起，并保活锁屏媒体控制卡片
    private func startBackgroundKeepAlive() {
        if let player = keepAlivePlayer {
            if !player.isPlaying { player.play() }
            return
        }
        let wavData = makeSilentWavData(durationSec: 1, sampleRate: 8000)
        if let player = try? AVAudioPlayer(data: wavData) {
            player.numberOfLoops = -1
            player.volume = 1.0
            player.prepareToPlay()
            player.play()
            keepAlivePlayer = player
        }
    }

    private func stopBackgroundKeepAlive() {
        keepAlivePlayer?.stop()
    }

    private func stopActiveSpeechOutputs() {
        synthesizer.stopSpeaking(at: .immediate)
        edgeAudioPlayer?.stop()
        edgeAudioPlayer = nil
    }

    private func makeSilentWavData(durationSec: Int, sampleRate: UInt32) -> Data {
        let numSamples = Int(sampleRate) * durationSec
        let dataSize = UInt32(numSamples * 2) // 16-bit mono
        let chunkSize = 36 + dataSize
        var d = Data()
        d.append(contentsOf: "RIFF".utf8)
        var cs = chunkSize.littleEndian
        d.append(Data(bytes: &cs, count: 4))
        d.append(contentsOf: "WAVEfmt ".utf8)
        var subchunk1: UInt32 = 16
        d.append(Data(bytes: &subchunk1, count: 4))
        var audioFmt: UInt16 = 1
        d.append(Data(bytes: &audioFmt, count: 2))
        var channels: UInt16 = 1
        d.append(Data(bytes: &channels, count: 2))
        var sr = sampleRate.littleEndian
        d.append(Data(bytes: &sr, count: 4))
        var byteRate = (sampleRate * 2).littleEndian
        d.append(Data(bytes: &byteRate, count: 4))
        var blockAlign: UInt16 = 2
        d.append(Data(bytes: &blockAlign, count: 2))
        var bitsPerSample: UInt16 = 16
        d.append(Data(bytes: &bitsPerSample, count: 2))
        d.append(contentsOf: "data".utf8)
        var ds = dataSize.littleEndian
        d.append(Data(bytes: &ds, count: 4))
        d.append(Data(count: Int(dataSize))) // 全 0 静音采样
        return d
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
            return
        }
        if type == .began && status == "playing" {
            pause()
        }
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

    // MARK: - 语音列表（微软 Edge 真人感语音 + 苹果本地增强/优质语音）

    func getAvailableVoices() -> (zh: [VoiceOption], en: [VoiceOption], selectedZh: String, selectedEn: String) {
        let all = AVSpeechSynthesisVoice.speechVoices()

        func sortAppleVoices(_ list: [AVSpeechSynthesisVoice]) -> [AVSpeechSynthesisVoice] {
            return list.sorted { a, b in
                if a.quality.rawValue != b.quality.rawValue {
                    return a.quality.rawValue > b.quality.rawValue
                }
                return a.name < b.name
            }
        }

        func toAppleOptions(_ list: [AVSpeechSynthesisVoice]) -> [VoiceOption] {
            return list.map { v in
                var tag = ""
                if #available(iOS 16.0, *), v.quality == .premium {
                    tag = " · 优质"
                } else if v.quality == .enhanced {
                    tag = " · 增强"
                }
                return VoiceOption(id: v.identifier, label: "苹果本地 · \(v.name) (\(v.language)\(tag))")
            }
        }

        let appleZh = toAppleOptions(sortAppleVoices(all.filter { $0.language.lowercased().hasPrefix("zh") }))
        let appleEn = toAppleOptions(sortAppleVoices(all.filter { $0.language.lowercased().hasPrefix("en") }))

        let zhOptions = EdgeTTSService.zhVoices + appleZh
        let enOptions = EdgeTTSService.enVoices + appleEn

        let savedZh = UserDefaults.standard.string(forKey: zhVoiceKey)
        let savedEn = UserDefaults.standard.string(forKey: enVoiceKey)

        let selectedZh = (savedZh != nil && zhOptions.contains(where: { $0.id == savedZh }))
            ? savedZh!
            : EdgeTTSService.defaultZhVoiceId
        let selectedEn = (savedEn != nil && enOptions.contains(where: { $0.id == savedEn }))
            ? savedEn!
            : EdgeTTSService.defaultEnVoiceId

        return (zhOptions, enOptions, selectedZh, selectedEn)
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
        startBackgroundKeepAlive()
        sessionToken += 1
        isSingleWordMode = false
        stopActiveSpeechOutputs()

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
        stopActiveSpeechOutputs()
        stopBackgroundKeepAlive()
        status = "idle"
        updateNowPlaying(isPlaying: false)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        onStateChange?(status, currentSentenceIndex, true)
    }

    func pause() {
        sessionToken += 1
        stopActiveSpeechOutputs()
        stopBackgroundKeepAlive()
        status = "paused"
        updateNowPlaying(isPlaying: false)
        onStateChange?(status, currentSentenceIndex, false)
    }

    func stop() {
        sessionToken += 1
        stopActiveSpeechOutputs()
        stopBackgroundKeepAlive()
        status = "idle"
        currentSentenceIndex = 0
        currentSegmentIndex = 0
        updateNowPlaying(isPlaying: false)
        onStateChange?(status, currentSentenceIndex, false)
    }

    func speakSingleWord(_ word: String, rate: Double) {
        setupAudioSession()
        sessionToken += 1
        let myToken = sessionToken
        isSingleWordMode = true
        stopActiveSpeechOutputs()

        let voiceId = selectedVoiceId(for: "en")
        if EdgeTTSService.isEdgeVoice(voiceId) {
            EdgeTTSService.shared.synthesize(text: word, voiceId: voiceId, rate: rate) { [weak self] mp3Data in
                DispatchQueue.main.async {
                    guard let self = self, self.sessionToken == myToken else { return }
                    if let data = mp3Data, self.playEdgeAudioData(data) {
                        return
                    }
                    self.speakWithAppleSynthesizer(text: word, lang: "en", rate: rate)
                }
            }
        } else {
            speakWithAppleSynthesizer(text: word, lang: "en", rate: rate)
        }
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
        let voiceId = selectedVoiceId(for: seg.lang)
        let myToken = sessionToken

        if EdgeTTSService.isEdgeVoice(voiceId) {
            prefetchNextSegment()
            EdgeTTSService.shared.synthesize(text: seg.text, voiceId: voiceId, rate: rate) { [weak self] mp3Data in
                DispatchQueue.main.async {
                    guard let self = self, self.sessionToken == myToken, self.status == "playing" else { return }
                    if let data = mp3Data, self.playEdgeAudioData(data) {
                        return
                    }
                    // 网络不可用或超时，自动无缝回退苹果本地语音，不中断朗读
                    self.speakWithAppleSynthesizer(text: seg.text, lang: seg.lang, rate: self.rate)
                }
            }
        } else {
            speakWithAppleSynthesizer(text: seg.text, lang: seg.lang, rate: rate)
        }
    }

    private func prefetchNextSegment() {
        var nextSentIdx = currentSentenceIndex
        var nextSegIdx = currentSegmentIndex + 1

        if nextSentIdx < sentences.count {
            let currSegs = sentences[nextSentIdx].segments
            if nextSegIdx >= currSegs.count {
                nextSentIdx += 1
                nextSegIdx = 0
            }
        }

        guard nextSentIdx < sentences.count else { return }
        let nextSegs = sentences[nextSentIdx].segments
        guard nextSegIdx < nextSegs.count else { return }

        let nextSeg = nextSegs[nextSegIdx]
        let nextVoiceId = selectedVoiceId(for: nextSeg.lang)
        if EdgeTTSService.isEdgeVoice(nextVoiceId) {
            EdgeTTSService.shared.prefetch(text: nextSeg.text, voiceId: nextVoiceId, rate: rate)
        }
    }

    private func playEdgeAudioData(_ data: Data) -> Bool {
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.prepareToPlay()
            edgeAudioPlayer = player
            return player.play()
        } catch {
            edgeAudioPlayer = nil
            return false
        }
    }

    private func speakWithAppleSynthesizer(text: String, lang: String, rate: Double) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = resolveAppleVoice(lang: lang)
        utterance.rate = mapRate(rate)
        synthesizer.speak(utterance)
    }

    private func selectedVoiceId(for lang: String) -> String {
        let voices = getAvailableVoices()
        return lang == "zh" ? voices.selectedZh : voices.selectedEn
    }

    private func resolveAppleVoice(lang: String) -> AVSpeechSynthesisVoice? {
        let id = selectedVoiceId(for: lang)
        if !id.isEmpty, !EdgeTTSService.isEdgeVoice(id), let matched = AVSpeechSynthesisVoice(identifier: id) {
            return matched
        }
        // 回退时优先选用已下载的苹果优质/增强版语音
        let prefix = lang == "zh" ? "zh" : "en"
        let candidates = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.lowercased().hasPrefix(prefix) }
            .sorted { $0.quality.rawValue > $1.quality.rawValue }
        if let best = candidates.first {
            return best
        }
        return AVSpeechSynthesisVoice(language: lang == "zh" ? "zh-CN" : "en-US")
    }

    private func mapRate(_ userRate: Double) -> Float {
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

    private func advanceToNextSegment() {
        guard status == "playing", currentSentenceIndex < sentences.count else { return }
        let segments = sentences[currentSentenceIndex].segments
        if currentSegmentIndex + 1 < segments.count {
            currentSegmentIndex += 1
        } else {
            currentSentenceIndex += 1
            currentSegmentIndex = 0
        }
        speakCurrentSegment()
    }

    // MARK: - AVAudioPlayerDelegate (Edge-TTS 播放完成)

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard player === edgeAudioPlayer else { return }
        edgeAudioPlayer = nil
        if isSingleWordMode {
            isSingleWordMode = false
            return
        }
        advanceToNextSegment()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        guard player === edgeAudioPlayer else { return }
        edgeAudioPlayer = nil
        if isSingleWordMode {
            isSingleWordMode = false
            return
        }
        advanceToNextSegment()
    }

    // MARK: - AVSpeechSynthesizerDelegate (苹果本地语音播放完成)

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if isSingleWordMode {
            isSingleWordMode = false
            return
        }
        advanceToNextSegment()
    }
}
