// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Combine
import LocalAuthentication

struct LocalCard: Codable, Identifiable {
    let id: UUID
    var name: String
    let fileExtension: String
    let size: Int
    let format: String
    let imported: Date
    let sha256: String
    var category: String?, note: String?, tags: String?
    var favorite: Bool?, pinned: Bool?, symbol: String?, tint: String?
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
    static let lockKey = "library.authentication.v1"
    private let preferences: UserDefaults?
    private var auth: LAContext?
    @Published private(set) var locked = false
    @Published private(set) var protection = false
    @Published private(set) var authNotice: String?
    init(root: URL? = nil, defaults: UserDefaults? = nil) {
        preferences = defaults ?? (root == nil ? UserDefaults.standard : nil)
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalCards", isDirectory: true)
        // Only the application library owns cleanup of interrupted shares.
        if root == nil, let urls = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil) {
            for url in urls where url.lastPathComponent.hasPrefix("CardExport-") {
                try? fm.removeItem(at: url)
            }
        }
        protection = preferences?.bool(forKey: Self.lockKey) == true
        locked = protection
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
        guard !locked else { cards = []; return }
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
                    guard card.id == id, Self.validMetadata(card), ["bin", "dump", "txt"].contains(card.fileExtension),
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
        guard !locked else { return }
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
        guard !locked else { throw CardLibraryError.storage }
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
        guard !locked else { return }
        do {
            var updated = card; updated.name = try Self.cleanName(name)
            try write(JSONEncoder().encode(updated), to: folder(card.id).appendingPathComponent("metadata.json")); reload()
        } catch let error as CardLibraryError { message = error.localizedDescription }
        catch { message = CardLibraryError.storage.localizedDescription }
    }
    func delete(_ card: LocalCard) {
        guard !locked else { return }
        do { try fm.removeItem(at: folder(card.id)); reload() }
        catch { message = CardLibraryError.storage.localizedDescription }
    }
    func verifiedData(_ card: LocalCard) throws -> Data {
        guard !locked else { throw CardLibraryError.storage }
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
        guard !locked else { throw CardLibraryError.storage }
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

extension LocalCard {
    static let symbols = ["creditcard.fill", "house.fill", "building.2.fill", "car.fill", "tram.fill", "tag.fill", "book.fill", "heart.fill"]
    static let colors = ["蓝", "青", "绿", "橙", "紫", "粉", "灰"]
    func matches(_ query: String) -> Bool {
        query.isEmpty || [name, category ?? "", tags ?? "", note ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

extension LocalCardLibrary {
    static func validMetadata(_ c: LocalCard) -> Bool {
        guard (try? cleanName(c.name)) == c.name, ["bin","dump","txt"].contains(c.fileExtension),
              (1...limit).contains(c.size), c.sha256.utf8.count == 64,
              c.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }), c.format.utf8.count <= 512,
              (c.category ?? "").utf8.count <= 120, (c.tags ?? "").utf8.count <= 512,
              (c.note ?? "").utf8.count <= 4096 else { return false }
        if let symbol = c.symbol, !LocalCard.symbols.contains(symbol) { return false }
        if let tint = c.tint, !LocalCard.colors.contains(tint) { return false }
        return true
    }
    func organize(_ card: LocalCard) throws {
        guard !locked, let index = cards.firstIndex(where: { $0.id == card.id }), Self.validMetadata(card) else { throw CardLibraryError.storage }
        var copy = cards[index]
        copy.category = card.category; copy.note = card.note; copy.tags = card.tags
        copy.favorite = card.favorite; copy.pinned = card.pinned; copy.tint = card.tint; copy.symbol = card.symbol
        try write(JSONEncoder().encode(copy), to: folder(copy.id).appendingPathComponent("metadata.json"))
        cards[index] = copy
    }
    func filtered(_ query: String, category: String?, favorites: Bool) -> [LocalCard] {
        let matching = cards.filter { $0.matches(query) && (category == nil || ($0.category ?? "") == category) && (!favorites || $0.favorite == true) }
        return matching.filter { $0.pinned == true } + matching.filter { $0.pinned != true }
    }
    func lock() {
        auth?.invalidate(); auth = nil
        guard protection else { return }
        locked = true; cards = []; message = nil; authNotice = nil
    }
    func authenticate(enable: Bool? = nil) {
        guard auth == nil, !locked || enable == nil else { return }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            authNotice = "请先设置系统锁屏密码。"; return
        }
        auth = context; authNotice = nil
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: enable == nil ? "解锁本地卡包" : "更改本地卡包保护") { [weak self, weak context] success, _ in
            DispatchQueue.main.async {
                guard let self = self, let context = context, self.auth === context else { return }
                self.auth = nil
                guard success else { self.authNotice = "未通过验证，请重试。"; return }
                if let enable = enable {
                    self.protection = enable; self.preferences?.set(enable, forKey: Self.lockKey)
                }
                self.locked = false; self.reload()
            }
        }
    }
}

extension LocalCardLibrary {
    private static let archiveLimit = 16 * 1024 * 1024
    private static let payloadLimit = 8 * 1024 * 1024
    private static let metadataLimit = 16 * 1024
    private static let recordLimit = 1000

    private enum BackupError: LocalizedError {
        case invalid, incomplete, conflict, limit, rollback
        var errorDescription: String? {
            switch self {
            case .invalid: return "备份已损坏、格式不支持或校验失败。"
            case .incomplete: return "本地记录不完整或已变化，请检查并刷新后再整库备份。"
            case .conflict: return "本地已有同一 ID 的不同数据或损坏记录，已取消恢复。"
            case .limit: return "备份最多 1000 条，原始数据共 8 MiB，单条元数据 16 KiB，JSON 文件 16 MiB。"
            case .rollback: return "恢复失败，部分新增目录未能清理，请检查本地记录。"
            }
        }
    }

    // Hash the original bytes, independent of JSON key order and date formatting on other systems.
    private struct Archive: Codable {
        let format: String
        let body: Data
        let sha256: String
    }

    private struct Record: Codable {
        let card: LocalCard
        let payload: Data
    }

    private struct Records: Decodable {
        let values: [Record]
        init(from decoder: Decoder) throws {
            var array = try decoder.unkeyedContainer()
            guard let count = array.count, count <= LocalCardLibrary.recordLimit else { throw BackupError.limit }
            guard count > 0 else { throw BackupError.invalid }
            var result = [Record]()
            var total = 0
            while !array.isAtEnd {
                let entry = try array.decode(Record.self)
                total += entry.payload.count
                guard total <= LocalCardLibrary.payloadLimit else { throw BackupError.limit }
                result.append(entry)
            }
            values = result
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func boundedRead(_ url: URL, limit: Int) throws -> Data {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, size > 0 else { throw BackupError.invalid }
        guard size <= limit else { throw BackupError.limit }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: size + 1) ?? Data()
        guard data.count == size else { throw BackupError.invalid }
        return data
    }

    private func checkCard(_ card: LocalCard, payload: Data) throws {
        guard Self.validMetadata(card), card.size == payload.count,
              (Date.distantPast...Date.distantFuture).contains(card.imported),
              card.format == Self.describe(payload, ext: card.fileExtension),
              card.sha256 == Self.digest(payload) else { throw BackupError.invalid }
        guard try JSONEncoder().encode(card).count <= Self.metadataLimit else { throw BackupError.limit }
    }

    private func libraryPaths() throws -> [String] {
        let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else { throw CardLibraryError.storage }
        return try fm.contentsOfDirectory(atPath: root.path)
    }

    private func localRecord(_ id: UUID) throws -> Record {
        let dir = folder(id)
        let info = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else { throw BackupError.incomplete }
        let meta = try boundedRead(dir.appendingPathComponent("metadata.json"), limit: Self.metadataLimit)
        let card = try JSONDecoder().decode(LocalCard.self, from: meta)
        guard card.id == id else { throw BackupError.incomplete }
        let payload = try readFile(dir.appendingPathComponent("payload"))
        try checkCard(card, payload: payload)
        return Record(card: card, payload: payload)
    }

    func backup(_ selection: [LocalCard]) throws -> URL {
        guard !locked else { throw CardLibraryError.storage }
        guard selection.count <= Self.recordLimit else { throw BackupError.limit }
        let ids = Set(selection.map { $0.id.uuidString })
        let paths = try libraryPaths()
        guard !ids.isEmpty, ids.count == selection.count, ids == Set(paths) else { throw BackupError.incomplete }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var records = [Record]()
        var total = 0, metadata = 0
        for card in selection {
            let record = try localRecord(card.id)
            let encoded = try encoder.encode(record.card)
            guard try encoder.encode(card) == encoded else { throw BackupError.incomplete }
            total += record.payload.count
            metadata += encoded.count
            // The outer JSON encodes the entire body in Base64.
            guard total <= Self.payloadLimit, metadata + total * 4 / 3 <= Self.archiveLimit * 3 / 4 else { throw BackupError.limit }
            records.append(record)
        }
        let body = try encoder.encode(records)
        let archive = Archive(format: "LinkCard/1", body: body, sha256: Self.digest(body))
        let data = try encoder.encode(archive)
        guard data.count <= Self.archiveLimit else { throw BackupError.limit }
        guard !locked else { throw CardLibraryError.storage }
        let dir = fm.temporaryDirectory.appendingPathComponent("CardExport-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        let url = dir.appendingPathComponent("LinkCard.json")
        do {
            try write(data, to: url)
            return url
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    private func readArchive(_ url: URL) throws -> [Record] {
        guard url.isFileURL, url.pathExtension.lowercased() == "json" else { throw BackupError.invalid }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
            result = Result { try self.boundedRead(source, limit: Self.archiveLimit) }
        }
        if let error = coordinationError { throw error }
        guard let result = result else { throw CardLibraryError.storage }
        let data = try result.get()
        do {
            let decoder = JSONDecoder()
            let archive = try decoder.decode(Archive.self, from: data)
            guard archive.format == "LinkCard/1", archive.sha256 == Self.digest(archive.body) else { throw BackupError.invalid }
            return try decoder.decode(Records.self, from: archive.body).values
        } catch is DecodingError { throw BackupError.invalid }
    }

    func restore(_ url: URL) throws -> Int {
        try restore(url, writeFile: write)
    }

    // Test seam for a write failure after one or more directories have been created.
    func restore(_ url: URL, writeFile: (Data, URL) throws -> Void) throws -> Int {
        guard !locked else { throw CardLibraryError.storage }
        let records = try readArchive(url)
        var seen = Set<UUID>()
        var additions = [Record]()
        let existing = Set(try libraryPaths().compactMap { UUID(uuidString: $0) })
        for record in records {
            let id = record.card.id
            guard seen.insert(id).inserted else { throw BackupError.invalid }
            try checkCard(record.card, payload: record.payload)
            if existing.contains(id) {
                guard let local = try? localRecord(id), local.payload == record.payload else { throw BackupError.conflict }
            } else {
                additions.append(record)
            }
        }
        var created = [URL]()
        do {
            for record in additions {
                guard !locked else { throw CardLibraryError.storage }
                let dir = folder(record.card.id)
                try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                created.append(dir)
                try writeFile(record.payload, dir.appendingPathComponent("payload"))
                try writeFile(JSONEncoder().encode(record.card), dir.appendingPathComponent("metadata.json"))
            }
            guard !locked else { throw CardLibraryError.storage }
        } catch {
            var failed = false
            for dir in created.reversed() {
                do { try fm.removeItem(at: dir) } catch { failed = true }
            }
            if failed { throw BackupError.rollback }
            throw error
        }
        reload()
        return created.count
    }
}
