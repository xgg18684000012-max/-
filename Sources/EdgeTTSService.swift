import Foundation
import Security

/// 微软 Edge 神经网络语音（Edge-TTS）原生客户端
/// 直连 speech.platform.bing.com，内置最新 Sec-MS-GEC v2 令牌算法与时钟偏差自动重试，无需第三方账号或代理
final class EdgeTTSService: NSObject {
    static let shared = EdgeTTSService()

    static let voicePrefix = "edge:"

    static let zhVoices: [VoiceOption] = [
        VoiceOption(id: "edge:zh-CN-XiaoxiaoNeural", label: "✨ Edge 晓晓（温暖自然女声 · 推荐）"),
        VoiceOption(id: "edge:zh-CN-YunxiNeural", label: "✨ Edge 云希（阳光自然男声）"),
        VoiceOption(id: "edge:zh-CN-YunyangNeural", label: "✨ Edge 云扬（新闻播报男声）"),
        VoiceOption(id: "edge:zh-CN-XiaoyiNeural", label: "✨ Edge 晓伊（活泼甜美女声）"),
        VoiceOption(id: "edge:zh-HK-HiuGaaiNeural", label: "✨ Edge 晓佳（粤语自然女声）"),
    ]

    static let enVoices: [VoiceOption] = [
        VoiceOption(id: "edge:en-US-EmmaMultilingualNeural", label: "✨ Edge Emma（美式自然女声 · 推荐）"),
        VoiceOption(id: "edge:en-US-AvaMultilingualNeural", label: "✨ Edge Ava（美式清晰女声）"),
        VoiceOption(id: "edge:en-US-AndrewMultilingualNeural", label: "✨ Edge Andrew（美式自然男声）"),
        VoiceOption(id: "edge:en-US-AriaNeural", label: "✨ Edge Aria（美式标准女声）"),
        VoiceOption(id: "edge:en-GB-SoniaNeural", label: "✨ Edge Sonia（英式标准女声）"),
        VoiceOption(id: "edge:en-GB-RyanNeural", label: "✨ Edge Ryan（英式自然男声）"),
    ]

    static let defaultZhVoiceId = "edge:zh-CN-XiaoxiaoNeural"
    static let defaultEnVoiceId = "edge:en-US-EmmaMultilingualNeural"

    private let trustedClientToken = "6A5AA1D4EAFF4E9FB37E23D68491D6F4"
    private let chromiumFullVersion = "143.0.3650.75"
    private let chromiumMajorVersion = "143"

    private let cacheQueue = DispatchQueue(label: "com.bilingualreader.edgetts.cache")
    private var audioCache: [String: Data] = [:]
    private var cacheOrder: [String] = []
    private let maxCacheEntries = 50
    private var inFlightCallbacks: [String: [(Data?) -> Void]] = [:]

    private let clockLock = NSLock()
    private var clockSkewSeconds: Double = 0.0

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()

    static func isEdgeVoice(_ voiceId: String) -> Bool {
        return voiceId.hasPrefix(voicePrefix)
    }

    static func rawVoiceName(from voiceId: String) -> String {
        if voiceId.hasPrefix(voicePrefix) {
            return String(voiceId.dropFirst(voicePrefix.count))
        }
        return voiceId
    }

    /// 预取音频并写入内存缓存（静默执行，用于下一句无缝衔接）
    func prefetch(text: String, voiceId: String, rate: Double) {
        guard Self.isEdgeVoice(voiceId) else { return }
        synthesize(text: text, voiceId: voiceId, rate: rate) { _ in }
    }

    /// 合成 MP3 音频数据；失败或超时返回 nil（上层将自动回退苹果本地语音）
    func synthesize(text: String, voiceId: String, rate: Double, completion: @escaping (Data?) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Self.isEdgeVoice(voiceId) else {
            completion(nil)
            return
        }

        let voiceName = Self.rawVoiceName(from: voiceId)
        let rateStr = formatRatePercent(rate)
        let key = "\(voiceName)|\(rateStr)|\(trimmed)"

        var cachedData: Data?
        var shouldStartNetwork = false

        cacheQueue.sync {
            if let hit = audioCache[key] {
                cachedData = hit
            } else if inFlightCallbacks[key] != nil {
                inFlightCallbacks[key]?.append(completion)
            } else {
                inFlightCallbacks[key] = [completion]
                shouldStartNetwork = true
            }
        }

        if let data = cachedData {
            completion(data)
            return
        }
        guard shouldStartNetwork else { return }

        performWebSocketSynthesis(text: trimmed, voiceName: voiceName, rateStr: rateStr, allowRetry: true) { [weak self] data in
            guard let self = self else { return }
            var callbacks: [(Data?) -> Void] = []
            self.cacheQueue.sync {
                if let valid = data, !valid.isEmpty {
                    self.audioCache[key] = valid
                    self.cacheOrder.removeAll { $0 == key }
                    self.cacheOrder.append(key)
                    if self.cacheOrder.count > self.maxCacheEntries, let oldest = self.cacheOrder.first {
                        self.cacheOrder.removeFirst()
                        self.audioCache.removeValue(forKey: oldest)
                    }
                }
                callbacks = self.inFlightCallbacks.removeValue(forKey: key) ?? []
            }
            for cb in callbacks {
                cb(data)
            }
        }
    }

    private func formatRatePercent(_ rate: Double) -> String {
        let pct = Int(round((rate - 1.0) * 100.0))
        return pct >= 0 ? "+\(pct)%" : "\(pct)%"
    }

    private func performWebSocketSynthesis(
        text: String,
        voiceName: String,
        rateStr: String,
        allowRetry: Bool,
        completion: @escaping (Data?) -> Void
    ) {
        let connectionId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let requestId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let secMsGec = generateSecMsGecV2()
        let secMsGecVersion = "2-\(chromiumFullVersion)"

        let urlStr = "wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1"
            + "?TrustedClientToken=\(trustedClientToken)"
            + "&ConnectionId=\(connectionId)"
            + "&Sec-MS-GEC=\(secMsGec)"
            + "&Sec-MS-GEC-Version=\(secMsGecVersion)"

        guard let url = URL(string: urlStr) else {
            completion(nil)
            return
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold", forHTTPHeaderField: "Origin")
        req.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chromiumMajorVersion).0.0.0 Safari/537.36 Edg/\(chromiumMajorVersion).0.0.0",
            forHTTPHeaderField: "User-Agent"
        )
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue("muid=\(generateMUID());", forHTTPHeaderField: "Cookie")

        let task = urlSession.webSocketTask(with: req)
        let lock = NSLock()
        var finished = false
        var audioBuffer = Data()

        func finish(_ result: Data?) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            lock.unlock()
            task.cancel(with: .normalClosure, reason: nil)
            completion(result)
        }

        // 超时兜底（6.5 秒内无完整音频即回退本地语音，不卡顿）
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6.5) {
            finish(nil)
        }

        let timestamp = jsDateString()
        let configMsg = "X-Timestamp:\(timestamp)\r\n"
            + "Content-Type:application/json; charset=utf-8\r\n"
            + "Path:speech.config\r\n\r\n"
            + "{\"context\":{\"synthesis\":{\"audio\":{\"metadataoptions\":{\"sentenceBoundaryEnabled\":\"false\",\"wordBoundaryEnabled\":\"false\"},\"outputFormat\":\"audio-24khz-48kbitrate-mono-mp3\"}}}}\r\n"

        let escapedText = escapeXML(text)
        let ssml = "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='en-US'>"
            + "<voice name='\(voiceName)'>"
            + "<prosody pitch='+0Hz' rate='\(rateStr)' volume='+0%'>\(escapedText)</prosody>"
            + "</voice></speak>"
        let ssmlMsg = "X-RequestId:\(requestId)\r\n"
            + "Content-Type:application/ssml+xml\r\n"
            + "X-Timestamp:\(timestamp)Z\r\n"
            + "Path:ssml\r\n\r\n"
            + ssml

        func receiveNext() {
            task.receive { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .data(let raw):
                        if raw.count >= 2 {
                            let headerLen = Int(raw[0]) * 256 + Int(raw[1])
                            let payloadStart = 2 + headerLen
                            if payloadStart <= raw.count {
                                let headerData = raw.subdata(in: 2..<payloadStart)
                                if let headerStr = String(data: headerData, encoding: .utf8),
                                   headerStr.contains("Path:audio") {
                                    audioBuffer.append(raw.subdata(in: payloadStart..<raw.count))
                                }
                            }
                        }
                        receiveNext()

                    case .string(let str):
                        if str.contains("Path:turn.end") {
                            finish(audioBuffer.isEmpty ? nil : audioBuffer)
                        } else {
                            receiveNext()
                        }

                    @unknown default:
                        receiveNext()
                    }

                case .failure:
                    // 若服务端返回 403 且带 Date 头，校准时钟偏差后自动重试一次
                    if allowRetry,
                       let httpResp = task.response as? HTTPURLResponse,
                       httpResp.statusCode == 403,
                       let dateHeader = httpResp.value(forHTTPHeaderField: "Date"),
                       self.adjustClockSkew(fromRFC2616Date: dateHeader) {
                        lock.lock()
                        let alreadyFinished = finished
                        finished = true
                        lock.unlock()
                        task.cancel(with: .normalClosure, reason: nil)
                        if !alreadyFinished {
                            self.performWebSocketSynthesis(
                                text: text,
                                voiceName: voiceName,
                                rateStr: rateStr,
                                allowRetry: false,
                                completion: completion
                            )
                        }
                        return
                    }
                    finish(nil)
                }
            }
        }

        task.resume()
        task.send(.string(configMsg)) { err in
            if err != nil {
                finish(nil)
                return
            }
            task.send(.string(ssmlMsg)) { err2 in
                if err2 != nil {
                    finish(nil)
                    return
                }
                receiveNext()
            }
        }
    }

    private func escapeXML(_ text: String) -> String {
        return text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private func jsDateString() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE MMM dd yyyy HH:mm:ss 'GMT+0000 (Coordinated Universal Time)'"
        return formatter.string(from: Date())
    }

    private func generateMUID() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02X", $0) }.joined()
    }

    private func adjustClockSkew(fromRFC2616Date dateStr: String) -> Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let serverDate = formatter.date(from: dateStr) else { return false }
        clockLock.lock()
        let clientNow = Date().timeIntervalSince1970 + clockSkewSeconds
        clockSkewSeconds += (serverDate.timeIntervalSince1970 - clientNow)
        clockLock.unlock()
        return true
    }

    // MARK: - Sec-MS-GEC v2 Token Generator (1:1 port of rany2/edge-tts drm.py)

    private static let winEpoch: Double = 11644473600.0

    private static let sha256Initial: [UInt32] = [
        0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
        0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19
    ]
    private static let sha256State: [UInt32] = [
        0xFD9FBEA2, 0x91243CE7, 0xBE499094, 0xCD2E1E0A,
        0x6C006F49, 0x04BD35AB, 0xFEB0A7E4, 0x03EFFBD2
    ]
    private static let sha256Schedule: [UInt32] = [
        0xEB24BF9E, 0x1558691F, 0xA0C09EE2, 0x0CFA32BA,
        0xA622EE8C, 0xD1DD9491, 0xC0DD25A0, 0xF9E70AB6,
        0xF0C31573, 0x7058CE4E, 0x7188E606, 0x00E5AB33,
        0xD258B060, 0x72766564
    ]
    private static let sha256RoundConstants: [UInt32] = [
        0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5,
        0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
        0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3,
        0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
        0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC,
        0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
        0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7,
        0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
        0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13,
        0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
        0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3,
        0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
        0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5,
        0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
        0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208,
        0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2
    ]
    private static let sha256Adjustment: UInt32 = 0xC9DC06A7
    private static let sha256BlockConstants: [UInt32] = {
        var arr = sha256RoundConstants
        arr[14] = sha256Adjustment
        return arr
    }()
    private static let sha256Sigma0Adjustment: UInt32 = 0x059C0B80
    private static let sha256Sigma1Adjustment: UInt32 = 0x000B92C0

    private static let cs64Coefficients: [(UInt32, UInt32)] = [
        (0xE82E91B1, 0xB32700D0),
        (0x44DE24C6, 0x88DFF51D),
        (0x3BEB65BC, 0x29514038),
        (0xC89C5933, 0xB328CBDF),
        (0x8D1EC211, 0xD405B4D5),
        (0x314EF5D5, 0x26E55F3C),
        (0xE92491B1, 0x607801C6),
        (0xF0A5B9D5, 0x82B2C1FB),
        (0x06064CF3, 0xFA51A3DA),
        (0xDA79FA60, 0x207CC464),
        (0xBED20560, 0x3C3C74F3),
        (0x89F9C9F8, 0xD2D14B61),
        (0x35FA38C6, 0xBB04A2C1),
        (0xCB49E3C6, 0xC5626167)
    ]
    private static let cs64Factor: UInt32 = 0x82893933
    private static let cs64Adjustment0: UInt32 = 0xF2F90B1A
    private static let cs64Adjustment1: UInt32 = 0x0B1A0000

    private func generateSecMsGecV2() -> String {
        clockLock.lock()
        let skew = clockSkewSeconds
        clockLock.unlock()

        var ticks = Date().timeIntervalSince1970 + skew
        ticks += Self.winEpoch
        ticks -= ticks.truncatingRemainder(dividingBy: 300.0)
        let ticksInt = UInt64(ticks) * 10_000_000
        let strToHash = "\(ticksInt)\(trustedClientToken)"
        let data = Array(strToHash.utf8)

        let digest = Self.sha256Digest(data)
        let (cs0, cs1) = Self.cs64Digest(data, digest: digest)
        var csBytes = [UInt8](repeating: 0, count: 8)
        csBytes[0] = UInt8(cs0 & 0xFF)
        csBytes[1] = UInt8((cs0 >> 8) & 0xFF)
        csBytes[2] = UInt8((cs0 >> 16) & 0xFF)
        csBytes[3] = UInt8((cs0 >> 24) & 0xFF)
        csBytes[4] = UInt8(cs1 & 0xFF)
        csBytes[5] = UInt8((cs1 >> 8) & 0xFF)
        csBytes[6] = UInt8((cs1 >> 16) & 0xFF)
        csBytes[7] = UInt8((cs1 >> 24) & 0xFF)

        let cs64Hex = csBytes.map { String(format: "%02X", $0) }.joined()
        let shaHex = digest.map { String(format: "%02X", $0) }.joined()
        return "\(cs64Hex)-\(shaHex)"
    }

    @inline(__always)
    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
        return (x >> n) | (x << (32 - n))
    }

    @inline(__always)
    private static func rol16(_ x: UInt32) -> UInt32 {
        return (x << 16) | (x >> 16)
    }

    @inline(__always)
    private static func sigma0(_ x: UInt32) -> UInt32 {
        return rotr(x, 7) ^ rotr(x, 18) ^ (x >> 3)
    }

    @inline(__always)
    private static func sigma1(_ x: UInt32) -> UInt32 {
        return rotr(x, 17) ^ rotr(x, 19) ^ (x >> 10)
    }

    private static func expandSchedule(_ words: inout [UInt32], from firstWord: Int = 16) {
        for i in firstWord..<64 {
            let s1 = sigma1(words[i - 2])
            let s0 = sigma0(words[i - 15])
            words.append(s1 &+ words[i - 7] &+ s0 &+ words[i - 16])
        }
    }

    private static func sha256Rounds(_ state: [UInt32], words: [UInt32], firstRound: Int = 0) -> [UInt32] {
        var a = state[0], b = state[1], c = state[2], d = state[3]
        var e = state[4], f = state[5], g = state[6], h = state[7]
        let constants = (firstRound == 14) ? sha256BlockConstants : sha256RoundConstants

        for i in firstRound..<64 {
            let S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = g ^ (e & (f ^ g))
            let t1 = h &+ S1 &+ ch &+ constants[i] &+ words[i]
            let S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) | (c & (a | b))
            let t2 = S0 &+ maj

            h = g
            g = f
            f = e
            e = d &+ t1
            d = c
            c = b
            b = a
            a = t1 &+ t2
        }
        return [a, b, c, d, e, f, g, h]
    }

    private static func sha256Init(_ prefix7: [UInt8]) -> [UInt32] {
        var words = [UInt32](repeating: 0, count: 14)
        let w14 = (UInt32(prefix7[0]) << 16) | (UInt32(prefix7[1]) << 8) | UInt32(prefix7[2])
        let w15 = (UInt32(prefix7[3]) << 24) | (UInt32(prefix7[4]) << 16) | (UInt32(prefix7[5]) << 8) | UInt32(prefix7[6])
        words.append(w14)
        words.append(w15)

        for i in 16..<30 {
            var value = sha256Schedule[i - 16]
            if i - 2 >= 14 {
                let s1 = (i == 16) ? (sigma1(words[i - 2]) ^ sha256Sigma1Adjustment) : sigma1(words[i - 2])
                value = value &+ s1
            }
            if i - 7 >= 14 {
                value = value &+ words[i - 7]
            }
            if i - 15 >= 14 {
                let s0 = (i == 29) ? (sigma0(words[i - 15]) ^ sha256Sigma0Adjustment) : sigma0(words[i - 15])
                value = value &+ s0
            }
            words.append(value)
        }

        let w30 = sigma1(words[28]) &+ words[23] &+ sigma0(words[15]) &+ words[14] &+ sha256Adjustment &- sha256RoundConstants[14]
        words.append(w30)
        expandSchedule(&words, from: 31)

        let working = sha256Rounds(sha256State, words: words, firstRound: 14)
        return (0..<8).map { sha256Initial[$0] &+ working[$0] }
    }

    private static func sha256Digest(_ data: [UInt8]) -> [UInt8] {
        let totalLen = 57 + data.count
        var padded = Array(data[7...])
        padded.append(0x80)
        let padZeros = ((55 - totalLen) % 64 + 64) % 64
        padded.append(contentsOf: [UInt8](repeating: 0, count: padZeros))

        let bitLen = UInt64(totalLen) * 8
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8((bitLen >> shift) & 0xFF))
        }

        var state = sha256Init(Array(data[0..<7]))
        var offset = 0
        while offset < padded.count {
            var words = [UInt32]()
            words.reserveCapacity(64)
            for j in 0..<16 {
                let b = offset + j * 4
                let w = (UInt32(padded[b]) << 24)
                    | (UInt32(padded[b + 1]) << 16)
                    | (UInt32(padded[b + 2]) << 8)
                    | UInt32(padded[b + 3])
                words.append(w)
            }
            expandSchedule(&words, from: 16)
            let working = sha256Rounds(state, words: words, firstRound: 0)
            for k in 0..<8 {
                state[k] = state[k] &+ working[k]
            }
            offset += 64
        }

        var out = [UInt8]()
        out.reserveCapacity(32)
        for s in state {
            out.append(UInt8((s >> 24) & 0xFF))
            out.append(UInt8((s >> 16) & 0xFF))
            out.append(UInt8((s >> 8) & 0xFF))
            out.append(UInt8(s & 0xFF))
        }
        return out
    }

    private static func wordsLE4Even(_ bytes: [UInt8]) -> [UInt32] {
        var padded = bytes
        let rem = padded.count % 4
        if rem != 0 {
            padded.append(contentsOf: [UInt8](repeating: 0, count: 4 - rem))
        }
        var words = [UInt32]()
        words.reserveCapacity(padded.count / 4 + 1)
        var i = 0
        while i < padded.count {
            let w = UInt32(padded[i])
                | (UInt32(padded[i + 1]) << 8)
                | (UInt32(padded[i + 2]) << 16)
                | (UInt32(padded[i + 3]) << 24)
            words.append(w)
            i += 4
        }
        if words.count % 2 == 1 {
            words.append(0)
        }
        return words
    }

    private static func cs64Digest(_ data: [UInt8], digest: [UInt8]) -> (UInt32, UInt32) {
        let keyA = (UInt32(digest[0]) | (UInt32(digest[1]) << 8) | (UInt32(digest[2]) << 16) | (UInt32(digest[3]) << 24)) | 1
        let keyB = (UInt32(digest[4]) | (UInt32(digest[5]) << 8) | (UInt32(digest[6]) << 16) | (UInt32(digest[7]) << 24)) | 1

        let factor0 = keyA &* cs64Factor
        let factor1 = keyB &* cs64Factor

        var terms = [UInt32]()
        var offsets = [UInt32]()
        for (idx, pair) in cs64Coefficients.enumerated() {
            terms.append(pair.0 &* (idx % 2 == 0 ? factor0 : factor1))
            offsets.append(pair.1)
        }

        var prefixed = [UInt8]()
        prefixed.reserveCapacity(data.count + 1)
        prefixed.append(0)
        prefixed.append(contentsOf: data)

        for (idx, word) in wordsLE4Even(prefixed).enumerated() {
            var term = word &* (idx % 2 == 0 ? keyA : keyB)
            var offset = rol16(word) &* (idx % 2 == 0 ? 0xEF0569FB : 0xC31713DB)
            if idx == 0 {
                term = term &+ (cs64Adjustment0 &* factor0)
                offset = offset &+ cs64Adjustment1
            }
            terms.append(term)
            offsets.append(offset)
        }

        var swapAcc: UInt32 = 0
        var swapLast: UInt32 = 0
        var state: UInt32 = 0
        var acc: UInt32 = 0

        var i = 0
        while i < terms.count {
            let x = terms[i]
            let y = terms[i + 1]

            var t = rol16(offsets[i] &+ x)
            var q = t &* 0x76F50F34
            swapAcc = swapAcc &+ (rol16(q) &* 0xC3EFEA97 &+ q)

            t = rol16(offsets[i + 1] &+ y)
            q = t &* 0x1881CE3C
            swapLast = rol16(q) &* 0x35BD1EC9 &+ q
            swapAcc = swapAcc &+ swapLast

            state = state &* keyA &+ x
            state = rol16(state) &* 0xCF98B111
            state = rol16(state) &* 0x87085B9F
            state = rol16(state) &* 0x12CEB96D
            state = rol16(state) &* 0x257E1D83
            acc = acc &+ state

            t = state &* keyB &+ y
            t = rol16(t) &* 0xA27416F5
            t = rol16(t) &* 0xD38396FF
            state = rol16(rol16(t) &* 0x7C932B89) &* 0xBFA49F69
            acc = acc &+ state

            i += 2
        }

        return (swapLast ^ state, swapAcc ^ acc)
    }
}
