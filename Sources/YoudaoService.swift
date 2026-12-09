import Foundation

final class YoudaoService {
    static let shared = YoudaoService()
    private init() {}

    func lookup(word rawWord: String, completion: @escaping (_ cached: Bool, _ entry: VocabEntry) -> Void) {
        let normalized = rawWord
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))

        guard !normalized.isEmpty else {
            completion(false, VocabEntry(word: rawWord, phonetic: "", meanings: ["无效单词"], examples: [], updatedAt: 0, queryCount: 1))
            return
        }

        var vocabMap = StorageManager.shared.loadVocabMap()
        if var existing = vocabMap[normalized] {
            existing.queryCount += 1
            existing.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
            vocabMap[normalized] = existing
            StorageManager.shared.saveVocabMap(vocabMap)
            completion(true, existing)
            return
        }

        guard let encoded = normalized.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://dict.youdao.com/jsonapi?q=\(encoded)") else {
            completion(false, VocabEntry(word: normalized, phonetic: "", meanings: ["查询地址无效"], examples: [], updatedAt: 0, queryCount: 1))
            return
        }

        var request = URLRequest(url: url, timeoutSec: 8)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: request) { data, _, error in
            if let error = error {
                let fallback = VocabEntry(
                    word: normalized,
                    phonetic: "",
                    meanings: ["网络查询失败：\(error.localizedDescription)"],
                    examples: [],
                    updatedAt: Int64(Date().timeIntervalSince1970 * 1000),
                    queryCount: 1
                )
                completion(false, fallback)
                return
            }

            let parsed = self.parseYoudaoResponse(word: normalized, data: data)
            if !parsed.meanings.isEmpty || !parsed.examples.isEmpty {
                var latest = StorageManager.shared.loadVocabMap()
                latest[normalized] = parsed
                StorageManager.shared.saveVocabMap(latest)
            }
            completion(false, parsed)
        }.resume()
    }

    private func parseYoudaoResponse(word: String, data: Data?) -> VocabEntry {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard let data = data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return VocabEntry(word: word, phonetic: "", meanings: ["暂无有道词典结果"], examples: [], updatedAt: now, queryCount: 1)
        }

        var phonetic = ""
        var meanings: [String] = []
        var examples: [VocabExample] = []

        if let ec = json["ec"] as? [String: Any],
           let words = ec["word"] as? [[String: Any]],
           let first = words.first {
            if let us = first["usphone"] as? String, !us.isEmpty {
                phonetic = "/\(us)/"
            } else if let uk = first["ukphone"] as? String, !uk.isEmpty {
                phonetic = "/\(uk)/"
            }

            if let trs = first["trs"] as? [[String: Any]] {
                for trGroup in trs {
                    guard let trArr = trGroup["tr"] as? [[String: Any]] else { continue }
                    for trItem in trArr {
                        guard let l = trItem["l"] as? [String: Any] else { continue }
                        if let text = l["i"] as? String, !text.isEmpty {
                            meanings.append(text)
                        } else if let arr = l["i"] as? [String] {
                            let joined = arr.joined()
                            if !joined.isEmpty { meanings.append(joined) }
                        }
                    }
                }
            }
        }

        // 兜底网络释义
        if meanings.isEmpty,
           let webTrans = json["web_trans"] as? [String: Any],
           let list = webTrans["web-translation"] as? [[String: Any]],
           let first = list.first,
           let trans = first["trans"] as? [[String: Any]] {
            let vals = trans.prefix(3).compactMap { $0["value"] as? String }
            if !vals.isEmpty {
                meanings.append("网络释义：" + vals.joined(separator: "；"))
            }
        }

        if let blng = json["blng_sents_part"] as? [String: Any],
           let pairs = blng["sentence-pair"] as? [[String: Any]] {
            for pair in pairs.prefix(2) {
                if let en = pair["sentence"] as? String,
                   let zh = pair["sentence-translation"] as? String {
                    examples.append(VocabExample(en: en, zh: zh))
                }
            }
        }

        if meanings.isEmpty && examples.isEmpty {
            meanings.append("网易有道词典暂未收录该词")
        }

        return VocabEntry(
            word: word,
            phonetic: phonetic,
            meanings: meanings,
            examples: examples,
            updatedAt: now,
            queryCount: 1
        )
    }
}

private extension URLRequest {
    init(url: URL, timeoutSec: TimeInterval) {
        self.init(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSec)
    }
}
