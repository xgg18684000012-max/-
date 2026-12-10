import UIKit
import WebKit
import UniformTypeIdentifiers

final class ViewController: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, UIDocumentPickerDelegate {
    private var webView: WKWebView!

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "nativeBridge")
        config.allowsInlineMediaPlayback = true

        webView = WKWebView(frame: view.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(webView)

        SpeechManager.shared.onStateChange = { [weak self] status, currentIndex, sleepEnded in
            DispatchQueue.main.async {
                self?.sendEventToWeb(fnName: "__onNativePlaybackState", payload: [
                    "status": status,
                    "currentIndex": currentIndex,
                    "sleepEnded": sleepEnded
                ])
            }
        }

        if let htmlURL = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") {
            webView.loadFileURL(htmlURL, allowingReadAccessTo: htmlURL.deletingLastPathComponent())
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "nativeBridge",
              let body = message.body as? [String: Any],
              let reqId = body["reqId"] as? String,
              let action = body["action"] as? String else {
            return
        }
        let data = body["data"] as? [String: Any] ?? [:]

        switch action {
        case "init":
            pushVoicesToWeb()
            reply(reqId: reqId, payload: ["ok": true])

        case "listDocs":
            let docs = StorageManager.shared.listDocs()
            replyCodable(reqId: reqId, payload: ["docs": docs])

        case "pickExternalFile":
            DispatchQueue.main.async {
                self.presentFilePicker()
            }
            reply(reqId: reqId, payload: ["ok": true])

        case "openDoc":
            let name = data["name"] as? String ?? ""
            if let doc = StorageManager.shared.openDoc(name: name) {
                reply(reqId: reqId, payload: [
                    "name": doc.name,
                    "text": doc.text,
                    "isMarkdown": doc.isMarkdown,
                    "currentIndex": doc.currentIndex,
                    "isExternalSynced": doc.isExternalSynced
                ])
            } else {
                reply(reqId: reqId, payload: ["error": "not_found"])
            }

        case "updateDocText":
            let name = data["name"] as? String ?? ""
            let text = data["text"] as? String ?? ""
            let syncedExternal = StorageManager.shared.updateDocText(name: name, text: text)
            reply(reqId: reqId, payload: ["ok": true, "syncedExternal": syncedExternal])

        case "exportDoc":
            let name = data["name"] as? String ?? "笔记"
            let text = data["text"] as? String ?? ""
            let format = data["format"] as? String ?? "docx"
            DispatchQueue.main.async {
                self.exportDocument(name: name, text: text, format: format)
            }
            reply(reqId: reqId, payload: ["ok": true])

        case "deleteDoc":
            let name = data["name"] as? String ?? ""
            StorageManager.shared.deleteDoc(name: name)
            reply(reqId: reqId, payload: ["ok": true])

        case "playFrom":
            let docName = data["docName"] as? String ?? ""
            let index = data["index"] as? Int ?? 0
            let rate = data["rate"] as? Double ?? 1.0
            if let rawSentences = data["sentences"],
               let jsonData = try? JSONSerialization.data(withJSONObject: rawSentences),
               let sentences = try? JSONDecoder().decode([SentencePayload].self, from: jsonData) {
                SpeechManager.shared.playFrom(docName: docName, index: index, rate: rate, sentences: sentences)
            }
            reply(reqId: reqId, payload: ["ok": true])

        case "pause":
            SpeechManager.shared.pause()
            reply(reqId: reqId, payload: ["ok": true])

        case "stop":
            SpeechManager.shared.stop()
            reply(reqId: reqId, payload: ["ok": true])

        case "setRate":
            let rate = data["rate"] as? Double ?? 1.0
            SpeechManager.shared.setRate(rate)
            reply(reqId: reqId, payload: ["ok": true])

        case "setSleepTimer":
            let minutes = data["minutes"] as? Int ?? 0
            SpeechManager.shared.setSleepTimer(minutes: minutes)
            reply(reqId: reqId, payload: ["ok": true])

        case "setVoices":
            let zhId = data["zhId"] as? String ?? ""
            let enId = data["enId"] as? String ?? ""
            SpeechManager.shared.setVoices(zhId: zhId, enId: enId)
            reply(reqId: reqId, payload: ["ok": true])

        case "speakWord":
            let word = data["word"] as? String ?? ""
            let rate = data["rate"] as? Double ?? 1.0
            SpeechManager.shared.speakSingleWord(word, rate: rate)
            reply(reqId: reqId, payload: ["ok": true])

        case "lookupWord":
            let word = data["word"] as? String ?? ""
            YoudaoService.shared.lookup(word: word) { [weak self] cached, entry in
                struct LookupResp: Codable {
                    let cached: Bool
                    let entry: VocabEntry
                }
                DispatchQueue.main.async {
                    self?.replyCodable(reqId: reqId, payload: LookupResp(cached: cached, entry: entry))
                }
            }

        case "listVocab":
            let words = StorageManager.shared.listVocabSorted()
            replyCodable(reqId: reqId, payload: ["words": words])

        default:
            reply(reqId: reqId, payload: ["error": "unknown_action"])
        }
    }

    // MARK: - iOS「文件 / iCloud」选择器与导出

    private func presentFilePicker() {
        var types: [UTType] = [.plainText, .utf8PlainText]
        if let md = UTType(filenameExtension: "md") { types.append(md) }
        if let docx = UTType(filenameExtension: "docx") { types.append(docx) }

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        if let doc = StorageManager.shared.importExternalFile(url: url) {
            sendEventToWeb(fnName: "__onNativeDocLoaded", payload: [
                "name": doc.name,
                "text": doc.text,
                "isMarkdown": doc.isMarkdown,
                "currentIndex": doc.currentIndex,
                "isExternalSynced": doc.isExternalSynced
            ])
        }
    }

    private func exportDocument(name: String, text: String, format: String) {
        let baseName = (name as NSString).deletingPathExtension
        let ext = (format == "txt" || format == "md" || format == "docx") ? format : "docx"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(baseName).\(ext)")
        let data: Data = (ext == "docx") ? DocxHelper.buildDocxData(from: text) : Data(text.utf8)

        do {
            try data.write(to: tempURL, options: .atomic)
            let activityVC = UIActivityViewController(activityItems: [tempURL], applicationActivities: nil)
            if let pop = activityVC.popoverPresentationController {
                pop.sourceView = self.view
                pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            }
            present(activityVC, animated: true)
        } catch {
            let alert = UIAlertController(title: "导出失败", message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            present(alert, animated: true)
        }
    }

    private func pushVoicesToWeb() {
        struct VoicesResp: Codable {
            let zhVoices: [VoiceOption]
            let enVoices: [VoiceOption]
            let selectedZh: String
            let selectedEn: String
        }
        let v = SpeechManager.shared.getAvailableVoices()
        let resp = VoicesResp(zhVoices: v.zh, enVoices: v.en, selectedZh: v.selectedZh, selectedEn: v.selectedEn)
        if let data = try? JSONEncoder().encode(resp),
           let json = String(data: data, encoding: .utf8) {
            webView.evaluateJavaScript("window.__onNativeVoices && window.__onNativeVoices(\(json));")
        }
    }

    private func reply(reqId: String, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__nativeCallback && window.__nativeCallback('\(reqId)', \(json));")
    }

    private func replyCodable<T: Encodable>(reqId: String, payload: T) {
        guard let data = try? JSONEncoder().encode(payload),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__nativeCallback && window.__nativeCallback('\(reqId)', \(json));")
    }

    private func sendEventToWeb(fnName: String, payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.\(fnName) && window.\(fnName)(\(json));")
    }
}
