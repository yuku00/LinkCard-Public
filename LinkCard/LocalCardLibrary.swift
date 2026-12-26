// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Combine

struct LocalCard: Codable, Identifiable {
    let id: UUID
    var name: String
    let fileExtension: String
    let size: Int
    let format: String
    let imported: Date
    let sha256: String
}

enum CardLibraryError: LocalizedError {
    case invalidName, invalidFile, tooLarge, storage, invalidHex
    var errorDescription: String? {
        switch self {
        case .invalidHex: return "请输入完整的十六进制字节，每两位一组，可用空白分隔。"
        case .invalidName: return "名称不能为空，不能包含路径、控制字符或 ..，最多 80 个字符。"
        case .invalidFile: return "请选择自己的 bin、dump 或 txt 普通文件；不支持空文件或符号链接。"
        case .tooLarge: return "文件超过 2 MiB 上限，未导入。"
        case .storage: return "本地文件操作失败。请检查可用空间，或解锁后重试。"
        }
    }
}

final class LocalCardLibrary: ObservableObject {
    @Published private(set) var cards = [LocalCard]()
    @Published var message: String?
    private let fm = FileManager.default
    static let limit = 2 * 1024 * 1024
    private let root: URL
    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalCards", isDirectory: true)
        // Only the application library owns cleanup of interrupted shares.
        if root == nil, let urls = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil) {
            for url in urls where url.lastPathComponent.hasPrefix("CardExport-") {
                try? fm.removeItem(at: url)
            }
        }
        reload()
    }
    static func cleanName(_ raw: String) throws -> String {
        let value = raw.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 80, !value.contains(".."),
              value.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil else { throw CardLibraryError.invalidName }
        return value
    }
    private func prepare() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true,
                               attributes: [.protectionKey: FileProtectionType.complete])
        var url = root; var values = URLResourceValues(); values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }
    func reload() {
        do {
            try prepare()
            let urls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])
            var loaded = [LocalCard](); var skipped = false
            for url in urls {
                do {
                    guard let id = UUID(uuidString: url.lastPathComponent),
                          try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw CardLibraryError.storage }
                    let data = try Data(contentsOf: url.appendingPathComponent("metadata.json"))
                    let card = try JSONDecoder().decode(LocalCard.self, from: data)
                    guard card.id == id, ["bin", "dump", "txt"].contains(card.fileExtension),
                          (1...Self.limit).contains(card.size), card.sha256.count == 64 else { throw CardLibraryError.storage }
                    _ = try Self.cleanName(card.name)
                    loaded.append(card)
                } catch { skipped = true }
            }
            cards = loaded.sorted { $0.imported > $1.imported }
            if skipped { message = "部分本地记录损坏，未展示；没有修改原文件。" }
        } catch { message = CardLibraryError.storage.localizedDescription }
    }
    func importFile(_ url: URL) {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var failure: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
            do { try importCoordinated(source) } catch { failure = error }
        }
        if let error = failure as? CardLibraryError { message = error.localizedDescription }
        else if failure != nil || coordinationError != nil { message = CardLibraryError.storage.localizedDescription }
    }
    private func importCoordinated(_ source: URL) throws {
        guard ["bin", "dump", "txt"].contains(source.pathExtension.lowercased()) else { throw CardLibraryError.invalidFile }
        _ = try Self.cleanName(source.lastPathComponent)
        try storeCopy(readFile(source), name: source.deletingPathExtension().lastPathComponent, ext: source.pathExtension)
    }
    private func readFile(_ source: URL) throws -> Data {
        let limit = Self.limit
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CardLibraryError.invalidFile }
        guard (values.fileSize ?? 0) <= limit else { throw CardLibraryError.tooLarge }
        let handle = try FileHandle(forReadingFrom: source); defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        try Self.validateSize(data)
        guard values.fileSize == data.count else { throw CardLibraryError.storage }
        return data
    }
    static func validateSize(_ data: Data) throws {
        let limit = Self.limit
        guard !data.isEmpty else { throw CardLibraryError.invalidFile }
        guard data.count <= limit else { throw CardLibraryError.tooLarge }
    }
    func storeCopy(_ data: Data, name: String, ext: String) throws {
        let name = try Self.cleanName(name)
        let ext = ext.lowercased()
        guard ["bin", "dump", "txt"].contains(ext) else { throw CardLibraryError.invalidFile }
        try Self.validateSize(data)
        let card = LocalCard(id: UUID(), name: name, fileExtension: ext, size: data.count,
                             format: Self.describe(data, ext: ext), imported: Date(),
                             sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        try prepare()
        let dir = folder(card.id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        do {
            try write(data, to: dir.appendingPathComponent("payload"))
            try write(JSONEncoder().encode(card), to: dir.appendingPathComponent("metadata.json"))
        } catch { try? fm.removeItem(at: dir); throw CardLibraryError.storage }
        cards.insert(card, at: 0)
    }
    static func describe(_ data: Data, ext: String) -> String {
        if ext == "txt", let text = String(data: data, encoding: .utf8) {
            var digits = 0
            for c in text where !c.isWhitespace {
                guard c.isASCII && c.isHexDigit else { return "UTF-8 文本 · 未识别卡格式" }
                digits += 1
            }
            if digits > 0, digits.isMultiple(of: 2) {
                return "十六进制文本候选 · \(digits / 2) 字节 · 完整性未验证"
            }
            return "UTF-8 文本 · 未识别卡格式"
        }
        if ext != "txt", [320, 540, 572, 1024, 2048, 4096].contains(data.count) {
            return "二进制转储候选 · 仅长度线索 · 卡型与完整性未验证"
        }
        return "未知格式 · 原样保存，不补齐缺失数据"
    }
    func rename(_ card: LocalCard, to name: String) {
        do {
            var updated = card; updated.name = try Self.cleanName(name)
            try write(JSONEncoder().encode(updated), to: folder(card.id).appendingPathComponent("metadata.json")); reload()
        } catch let error as CardLibraryError { message = error.localizedDescription }
        catch { message = CardLibraryError.storage.localizedDescription }
    }
    func delete(_ card: LocalCard) {
        do { try fm.removeItem(at: folder(card.id)); reload() }
        catch { message = CardLibraryError.storage.localizedDescription }
    }
    func verifiedData(_ card: LocalCard) throws -> Data {
        let dir = folder(card.id)
        let values = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false,
              ["bin", "dump", "txt"].contains(card.fileExtension) else { throw CardLibraryError.invalidFile }
        let data = try readFile(dir.appendingPathComponent("payload"))
        guard data.count == card.size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == card.sha256 else { throw CardLibraryError.storage }
        return data
    }
    func export(_ card: LocalCard) throws -> URL {
        let data = try verifiedData(card)
        let directory = fm.temporaryDirectory.appendingPathComponent("CardExport-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        let url = directory.appendingPathComponent(try Self.cleanName(card.name)).appendingPathExtension(card.fileExtension)
        do { try write(data, to: url); return url }
        catch { try? fm.removeItem(at: directory); throw error }
    }
    static func removeExport(_ url: URL?) {
        guard let url = url, url.deletingLastPathComponent().lastPathComponent.hasPrefix("CardExport-") else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

enum CardBytes {
    static let pageSize = 128
    static func pageRange(_ data: Data, page: Int, utf8: Bool) -> Range<Int> {
        func boundary(_ offset: Int) -> Int {
            var i = data.startIndex + min(data.count, offset)
            // Move both ends to the same scalar boundary on adjacent UTF-8 pages.
            while utf8 && i > data.startIndex && i < data.endIndex && data[i] & 0xC0 == 0x80 { i -= 1 }
            return i
        }
        return boundary(page * pageSize)..<boundary((page + 1) * pageSize)
    }
    static func hex(_ data: Data) -> String {
        stride(from: data.startIndex, to: data.endIndex, by: 8).map { i in
            data[i..<min(i + 8, data.endIndex)].map { String(format: "%02X", $0) }.joined(separator: " ")
        }.joined(separator: "\n")
    }
    static func replacing(_ data: Data, range: Range<Int>, with text: String, utf8: Bool) throws -> Data {
        let replacement = try utf8 ? Data(text.utf8) : parse(text)
        var edited = data
        edited.replaceSubrange(range, with: replacement)
        try LocalCardLibrary.validateSize(edited)
        return edited
    }
    static func differences(_ a: Data, _ b: Data) -> [Int] {
        var offsets = [Int]()
        for i in 0..<min(a.count, b.count) where a[a.startIndex+i] != b[b.startIndex+i] { offsets.append(i) }
        offsets.append(contentsOf: min(a.count,b.count)..<max(a.count,b.count))
        return offsets
    }
    static func parse(_ text: String) throws -> Data {
        var bytes = Data(), high: UInt8?
        for c in text where !c.isWhitespace {
            guard c.isASCII, let value = UInt8(String(c), radix: 16) else { throw CardLibraryError.invalidHex }
            if let h = high { bytes.append(h * 16 + value); high = nil } else { high = value }
            guard bytes.count <= LocalCardLibrary.limit else { throw CardLibraryError.tooLarge }
        }
        guard high == nil else { throw CardLibraryError.invalidHex }
        return bytes
    }
}
