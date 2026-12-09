import Foundation
import Compression

enum DocxHelper {
    // MARK: - 读取 .docx 提取纯文本

    static func extractText(from data: Data) -> String? {
        guard let xmlData = extractEntry(named: "word/document.xml", fromZip: data) else {
            return nil
        }
        let parser = DocumentXMLParser(data: xmlData)
        return parser.parseText()
    }

    private static func extractEntry(named targetName: String, fromZip data: Data) -> Data? {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 22 else { return nil }

        // 从末尾查找 End of Central Directory (PK\x05\x06)
        var eocdOffset = -1
        let minOffset = max(0, count - 65557)
        var i = count - 22
        while i >= minOffset {
            if bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard eocdOffset >= 0 else { return nil }

        let cdOffset = Int(readUInt32(bytes, at: eocdOffset + 16))
        let totalEntries = Int(readUInt16(bytes, at: eocdOffset + 10))
        var cursor = cdOffset

        for _ in 0..<totalEntries {
            guard cursor + 46 <= count,
                  bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B,
                  bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02 else {
                break
            }
            let method = readUInt16(bytes, at: cursor + 10)
            let compSize = Int(readUInt32(bytes, at: cursor + 20))
            let uncompSize = Int(readUInt32(bytes, at: cursor + 24))
            let nameLen = Int(readUInt16(bytes, at: cursor + 28))
            let extraLen = Int(readUInt16(bytes, at: cursor + 30))
            let commentLen = Int(readUInt16(bytes, at: cursor + 32))
            let localOffset = Int(readUInt32(bytes, at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= count else { break }
            let entryName = String(bytes: bytes[nameStart..<nameEnd], encoding: .utf8) ?? ""

            if entryName == targetName {
                guard localOffset + 30 <= count else { return nil }
                let localNameLen = Int(readUInt16(bytes, at: localOffset + 26))
                let localExtraLen = Int(readUInt16(bytes, at: localOffset + 28))
                let dataStart = localOffset + 30 + localNameLen + localExtraLen
                let dataEnd = dataStart + compSize
                guard dataEnd <= count else { return nil }
                let slice = Data(bytes[dataStart..<dataEnd])

                if method == 0 {
                    return slice
                } else if method == 8 {
                    return inflateRawDeflate(slice, expectedSize: max(uncompSize, 65536))
                }
                return nil
            }

            cursor = nameEnd + extraLen + commentLen
        }
        return nil
    }

    private static func inflateRawDeflate(_ data: Data, expectedSize: Int) -> Data? {
        var capacity = max(expectedSize, data.count * 4)
        for _ in 0..<4 {
            var dst = [UInt8](repeating: 0, count: capacity)
            let decodedCount = data.withUnsafeBytes { rawBuf -> Int in
                guard let srcPtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compression_decode_buffer(&dst, capacity, srcPtr, data.count, nil, COMPRESSION_ZLIB)
            }
            if decodedCount > 0 && decodedCount < capacity {
                return Data(dst.prefix(decodedCount))
            }
            capacity *= 2
        }
        return nil
    }

    // MARK: - 生成标准 .docx 文件

    static func buildDocxData(from text: String) -> Data {
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
        </Types>
        """

        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """

        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var bodyXml = ""
        for line in lines {
            let escaped = escapeXml(line)
            bodyXml += "<w:p><w:r><w:t xml:space=\"preserve\">\(escaped)</w:t></w:r></w:p>"
        }

        let documentXml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>\(bodyXml)<w:sectPr/></w:body>
        </w:document>
        """

        let entries: [(String, Data)] = [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rels.utf8)),
            ("word/document.xml", Data(documentXml.utf8))
        ]
        return buildZipStore(entries: entries)
    }

    private static func escapeXml(_ s: String) -> String {
        return s
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func buildZipStore(entries: [(String, Data)]) -> Data {
        var out = Data()
        var centralDir = Data()

        for (name, payload) in entries {
            let nameData = Data(name.utf8)
            let crc = crc32(payload)
            let offset = UInt32(out.count)
            let size = UInt32(payload.count)

            // Local file header
            appendUInt32(&out, 0x04034B50)
            appendUInt16(&out, 20)
            appendUInt16(&out, 0x0800) // UTF-8
            appendUInt16(&out, 0)      // Store
            appendUInt16(&out, 0)
            appendUInt16(&out, 0)
            appendUInt32(&out, crc)
            appendUInt32(&out, size)
            appendUInt32(&out, size)
            appendUInt16(&out, UInt16(nameData.count))
            appendUInt16(&out, 0)
            out.append(nameData)
            out.append(payload)

            // Central directory header
            appendUInt32(&centralDir, 0x02014B50)
            appendUInt16(&centralDir, 20)
            appendUInt16(&centralDir, 20)
            appendUInt16(&centralDir, 0x0800)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt32(&centralDir, crc)
            appendUInt32(&centralDir, size)
            appendUInt32(&centralDir, size)
            appendUInt16(&centralDir, UInt16(nameData.count))
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt32(&centralDir, 0)
            appendUInt32(&centralDir, offset)
            centralDir.append(nameData)
        }

        let cdOffset = UInt32(out.count)
        let cdSize = UInt32(centralDir.count)
        out.append(centralDir)

        // End of central directory
        appendUInt32(&out, 0x06054B50)
        appendUInt16(&out, 0)
        appendUInt16(&out, 0)
        appendUInt16(&out, UInt16(entries.count))
        appendUInt16(&out, UInt16(entries.count))
        appendUInt32(&out, cdSize)
        appendUInt32(&out, cdOffset)
        appendUInt16(&out, 0)
        return out
    }

    private static func readUInt16(_ b: [UInt8], at i: Int) -> UInt16 {
        return UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }

    private static func readUInt32(_ b: [UInt8], at i: Int) -> UInt32 {
        return UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }

    private static func appendUInt16(_ d: inout Data, _ v: UInt16) {
        var le = v.littleEndian
        d.append(Data(bytes: &le, count: 2))
    }

    private static func appendUInt32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        d.append(Data(bytes: &le, count: 4))
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : (crc >> 1)
            }
        }
        return crc ^ 0xFFFFFFFF
    }
}

private final class DocumentXMLParser: NSObject, XMLParserDelegate {
    private let parser: XMLParser
    private var paragraphs: [String] = []
    private var currentParagraph = ""
    private var insideText = false

    init(data: Data) {
        self.parser = XMLParser(data: data)
        super.init()
        self.parser.delegate = self
    }

    func parseText() -> String {
        parser.parse()
        return paragraphs.joined(separator: "\n")
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "w:p" {
            currentParagraph = ""
        } else if elementName == "w:t" {
            insideText = true
        } else if elementName == "w:br" {
            currentParagraph += "\n"
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideText {
            currentParagraph += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "w:t" {
            insideText = false
        } else if elementName == "w:p" {
            paragraphs.append(currentParagraph)
            currentParagraph = ""
        }
    }
}
