import Foundation

struct VocabExample: Codable {
    let en: String
    let zh: String
}

struct VocabEntry: Codable {
    let word: String
    var phonetic: String
    var meanings: [String]
    var examples: [VocabExample]
    var updatedAt: Int64
    var queryCount: Int
}

struct DocMeta: Codable {
    let name: String
    let currentIndex: Int
    let updatedAt: Int64
    let isExternalSynced: Bool
}

final class StorageManager {
    static let shared = StorageManager()

    private let docsDir: URL
    private let vocabURL: URL
    private let progressURL: URL
    private let bookmarksURL: URL

    private init() {
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.docsDir = root.appendingPathComponent("上传文档", isDirectory: true)
        self.vocabURL = root.appendingPathComponent("缓存单词库.json")
        self.progressURL = root.appendingPathComponent("阅读进度.json")
        self.bookmarksURL = root.appendingPathComponent("外部关联.json")
        try? FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
    }

    // MARK: - 文档读写与外部文件同步

    func listDocs() -> [DocMeta] {
        let progress = loadProgressMap()
        let bookmarks = loadBookmarkMap()
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: docsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let valid = urls.filter {
            let ext = $0.pathExtension.lowercased()
            return ext == "txt" || ext == "md" || ext == "docx"
        }

        let sorted = valid.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }

        return sorted.map { url in
            let name = url.lastPathComponent
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            return DocMeta(
                name: name,
                currentIndex: progress[name] ?? 0,
                updatedAt: Int64(date.timeIntervalSince1970 * 1000),
                isExternalSynced: bookmarks[name] != nil
            )
        }
    }

    func importExternalFile(url: URL) -> (name: String, text: String, isMarkdown: Bool, currentIndex: Int, isExternalSynced: Bool)? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }

        var readData: Data?
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { readURL in
            readData = try? Data(contentsOf: readURL)
        }

        guard let data = readData else { return nil }
        let safeName = url.lastPathComponent
        let localTarget = docsDir.appendingPathComponent(safeName)
        try? data.write(to: localTarget, options: .atomic)

        var isExternalSynced = false
        if let bookmarkData = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
            var map = loadBookmarkMap()
            map[safeName] = bookmarkData.base64EncodedString()
            saveBookmarkMap(map)
            isExternalSynced = true
        }

        let ext = (safeName as NSString).pathExtension.lowercased()
        let text = extractText(from: data, ext: ext)
        let progress = loadProgressMap()[safeName] ?? 0
        return (safeName, text, ext == "md", progress, isExternalSynced)
    }

    func openDoc(name: String) -> (name: String, text: String, isMarkdown: Bool, currentIndex: Int, isExternalSynced: Bool)? {
        let safeName = (name as NSString).lastPathComponent
        let ext = (safeName as NSString).pathExtension.lowercased()
        let bookmarks = loadBookmarkMap()
        var isExternalSynced = false
        var data: Data?

        // 若关联了外部「文件」/ iCloud 原文件，优先读取最新内容
        if let b64 = bookmarks[safeName],
           let bData = Data(base64Encoded: b64) {
            var isStale = false
            if let extURL = try? URL(resolvingBookmarkData: bData, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) {
                let accessing = extURL.startAccessingSecurityScopedResource()
                defer { if accessing { extURL.stopAccessingSecurityScopedResource() } }
                let coordinator = NSFileCoordinator()
                var err: NSError?
                coordinator.coordinate(readingItemAt: extURL, options: [], error: &err) { u in
                    data = try? Data(contentsOf: u)
                }
                if data != nil {
                    isExternalSynced = true
                    try? data?.write(to: docsDir.appendingPathComponent(safeName), options: .atomic)
                }
            }
        }

        if data == nil {
            let target = docsDir.appendingPathComponent(safeName)
            data = try? Data(contentsOf: target)
        }

        guard let fileData = data else { return nil }
        let text = extractText(from: fileData, ext: ext)
        let progress = loadProgressMap()[safeName] ?? 0
        return (safeName, text, ext == "md", progress, isExternalSynced)
    }

    @discardableResult
    func updateDocText(name: String, text: String) -> Bool {
        let safeName = (name as NSString).lastPathComponent
        let ext = (safeName as NSString).pathExtension.lowercased()
        let outData: Data = (ext == "docx") ? DocxHelper.buildDocxData(from: text) : Data(text.utf8)

        let localTarget = docsDir.appendingPathComponent(safeName)
        try? outData.write(to: localTarget, options: .atomic)

        var syncedExternal = false
        let bookmarks = loadBookmarkMap()
        if let b64 = bookmarks[safeName],
           let bData = Data(base64Encoded: b64) {
            var isStale = false
            if let extURL = try? URL(resolvingBookmarkData: bData, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) {
                let accessing = extURL.startAccessingSecurityScopedResource()
                defer { if accessing { extURL.stopAccessingSecurityScopedResource() } }
                let coordinator = NSFileCoordinator()
                var err: NSError?
                coordinator.coordinate(writingItemAt: extURL, options: .forReplacing, error: &err) { u in
                    do {
                        try outData.write(to: u, options: .atomic)
                        syncedExternal = true
                    } catch {
                        syncedExternal = false
                    }
                }
            }
        }
        return syncedExternal
    }

    func deleteDoc(name: String) {
        let safeName = (name as NSString).lastPathComponent
        let target = docsDir.appendingPathComponent(safeName)
        try? FileManager.default.removeItem(at: target)

        var pMap = loadProgressMap()
        pMap.removeValue(forKey: safeName)
        saveProgressMap(pMap)

        var bMap = loadBookmarkMap()
        bMap.removeValue(forKey: safeName)
        saveBookmarkMap(bMap)
    }

    func saveProgress(name: String, index: Int) {
        let safeName = (name as NSString).lastPathComponent
        var map = loadProgressMap()
        map[safeName] = index
        saveProgressMap(map)
    }

    private func extractText(from data: Data, ext: String) -> String {
        if ext == "docx" {
            return DocxHelper.extractText(from: data) ?? "无法解析该 .docx 文件，请确认是标准 Word 文档。"
        }
        return decodeText(data: data)
    }

    private func decodeText(data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let gbkEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: gbkEnc) ?? String(decoding: data, as: UTF8.self)
    }

    private func loadProgressMap() -> [String: Int] {
        guard let data = try? Data(contentsOf: progressURL),
              let map = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return [:]
        }
        return map
    }

    private func saveProgressMap(_ map: [String: Int]) {
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: progressURL, options: .atomic)
        }
    }

    private func loadBookmarkMap() -> [String: String] {
        guard let data = try? Data(contentsOf: bookmarksURL),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return map
    }

    private func saveBookmarkMap(_ map: [String: String]) {
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: bookmarksURL, options: .atomic)
        }
    }

    // MARK: - 缓存单词库

    func loadVocabMap() -> [String: VocabEntry] {
        guard let data = try? Data(contentsOf: vocabURL),
              let map = try? JSONDecoder().decode([String: VocabEntry].self, from: data) else {
            return [:]
        }
        return map
    }

    func saveVocabMap(_ map: [String: VocabEntry]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(map) {
            try? data.write(to: vocabURL, options: .atomic)
        }
    }

    func listVocabSorted() -> [VocabEntry] {
        return loadVocabMap().values.sorted { $0.updatedAt > $1.updatedAt }
    }
}
