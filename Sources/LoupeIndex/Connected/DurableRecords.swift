import Foundation
import GRDB

protocol DurableRecord: Codable, Equatable, Sendable {
    /// Unique in its file.
    var recordID: String { get }
}

/// A list kept in the library's `.loupe` folder, with the safety of the list of cloud-only photos (`CloudRecords`): it is
/// replaced whole or not at all, the one before its last change is kept (`<name>.previous.json`), the index has a copy
/// (`durable_entry`), a damaged file is set aside, and one by a newer Loupe is only read.
///
/// A readable file counts alone. The other two only fill in for one that is missing or damaged.
final class DurableRecords<Entry: DurableRecord>: @unchecked Sendable {
    private static var currentVersion: Int { 1 }

    private let url: URL
    private let index: LibraryIndex
    /// Which list this is in `durable_entry`.
    private let store: String
    private let lock = NSRecursiveLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var stamp: (size: Int64, modified: Double)?
    private var isLoaded = false, isReadOnly = false, isDamaged = false

    init(url: URL, index: LibraryIndex, store: String) {
        (self.url, self.index, self.store) = (url, index, store)
    }

    private var previousURL: URL {
        let name = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent().appendingPathComponent(name + ".previous.json")
    }

    // MARK: - Reading

    /// In the order they were added.
    func all() -> [Entry] { lock.withLock { load(); return order.compactMap { entries[$0] } } }

    func entry(_ id: String) -> Entry? { lock.withLock { load(); return entries[id] } }

    private struct Stored: Codable {
        var version: Int
        var entries: [Lossy]
    }

    /// An entry that can't be read is left out, and counts as damage.
    private struct Lossy: Codable {
        var entry: Entry?
        init(_ entry: Entry) { self.entry = entry }
        init(from decoder: any Decoder) throws { entry = try? Entry(from: decoder) }
        func encode(to encoder: any Encoder) throws { try entry?.encode(to: encoder) }
    }

    private func load() {
        let now = FileHash.stamp(url)
        if isLoaded, now?.size == stamp?.size, now?.modified == stamp?.modified { return }
        entries = [:]
        order = []
        (isReadOnly, isDamaged) = (false, false)
        var isComplete = false
        if now != nil || FileManager.default.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url) {
                if let stored = try? JSONDecoder().decode(Stored.self, from: data) {
                    add(stored.entries.compactMap(\.entry))
                    isReadOnly = stored.version > Self.currentVersion
                    isDamaged = !isReadOnly && stored.entries.contains { $0.entry == nil }
                    isComplete = !isDamaged
                } else {
                    isDamaged = true
                }
            } else {
                isReadOnly = true  // it is there, but can't be opened
            }
        }
        if !isComplete {
            add(mirrored())
            if let data = try? Data(contentsOf: previousURL), let stored = try? JSONDecoder().decode(Stored.self, from: data) {
                add(stored.entries.compactMap(\.entry))
            }
        }
        stamp = now
        isLoaded = true
        if isComplete, mirrored() != order.compactMap({ entries[$0] }) { try? mirror(order.compactMap { entries[$0] }, replacing: nil) }
    }

    /// Those already known stay as they are.
    private func add(_ more: [Entry]) {
        for entry in more where entries[entry.recordID] == nil {
            entries[entry.recordID] = entry
            order.append(entry.recordID)
        }
    }

    // MARK: - Changing

    /// Adds entries or changes the ones with the same id, and forgets `removed`.
    func save(_ changed: [Entry], removing removed: [String] = []) throws {
        try lock.withLock {
            load()
            guard changed.contains(where: { entries[$0.recordID] != $0 }) || removed.contains(where: { entries[$0] != nil })
            else { return }
            let before = (entries, order)
            for id in removed { entries[id] = nil }
            for entry in changed { entries[entry.recordID] = entry }
            let known = Set(order)
            order = order.filter { entries[$0] != nil } + changed.map(\.recordID).filter { !known.contains($0) }
            do { try write() } catch {
                (entries, order) = before
                throw error
            }
            try? mirror(changed, replacing: changed.map(\.recordID) + removed)  // read again from the file if that fails
        }
    }

    private func write() throws {
        guard !isReadOnly else { throw ConnectedFolderError.readOnly }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if isDamaged {
            let name = url.deletingPathExtension().lastPathComponent
            try fm.copyItem(
                at: url, to: url.deletingLastPathComponent().appendingPathComponent("\(name)-damaged-\(UUID().uuidString).json"))
        } else if let current = try? Data(contentsOf: url) {
            try CloudRecords.writeDurably(current, to: previousURL)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let stored = Stored(version: Self.currentVersion, entries: order.compactMap { entries[$0] }.map(Lossy.init))
        try CloudRecords.writeDurably(try encoder.encode(stored), to: url)
        stamp = FileHash.stamp(url)
        isDamaged = false
    }

    // MARK: - The index's copy

    private func mirrored() -> [Entry] {
        let texts = try? index.dbPool.read {
            try String.fetchAll($0, sql: "SELECT entry FROM durable_entry WHERE store = ? ORDER BY rowid", arguments: [store])
        }
        return (texts ?? []).compactMap { try? JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
    }

    private func mirror(_ entries: [Entry], replacing ids: [String]?) throws {
        let encoder = JSONEncoder()
        let texts = try entries.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        try index.dbPool.write { db in
            if let ids {
                for id in ids { try db.execute(sql: "DELETE FROM durable_entry WHERE store = ? AND id = ?", arguments: [store, id]) }
            } else {
                try db.execute(sql: "DELETE FROM durable_entry WHERE store = ?", arguments: [store])
            }
            for (entry, text) in zip(entries, texts) {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO durable_entry(store, id, entry) VALUES (?, ?, ?)",
                    arguments: [store, entry.recordID, text])
            }
        }
    }
}
