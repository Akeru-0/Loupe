import Foundation
import GRDB
import Testing
import LoupeCore
@testable import LoupeIndex

/// The Utilities views about albums and the cloud: Not in an Album, Backed Up, Not Backed Up, Only in Cloud, Kept on This
/// Mac and Leaving Soon.
@Suite struct UtilityScopeTests {
    private let index: LibraryIndex

    init() throws {
        index = try LibraryIndex(databaseURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("loupe-utility-\(UUID().uuidString).sqlite"))
        try index.dbPool.write { try $0.execute(sql: "INSERT OR REPLACE INTO library_meta(key, value) VALUES ('root', '/lib')") }
    }

    /// A photo with one version per file: (name, size), only in the cloud with a `cloudID`; `edit` makes the last an edited
    /// version.
    @discardableResult
    private func photo(
        _ folder: String, _ stem: String, files: [(String, Int64)] = [], fav: Bool = false, lc: Bool = false,
        keep: Bool = false, cloudID: String? = nil, connected: String? = nil, edit: Bool = false
    ) throws -> Int64 {
        try index.dbPool.write { db in
            var p = PhotoRecord(
                locationId: "L", folderPath: folder, stem: stem, stemKey: stem.lowercased(), addedDate: Date(timeIntervalSince1970: 1000),
                isFavorite: fav, hasLightCraftEdits: lc, keepLocal: keep, cloudID: cloudID, connectedFolder: connected)
            try p.insert(db)
            for (i, (name, size)) in files.enumerated() {
                let path = folder.isEmpty ? name : folder + "/" + name
                let kind = edit && i == files.count - 1 ? VersionKind.edit.rawValue : "jpeg"
                try db.execute(
                    sql: """
                        INSERT INTO version(photoId, path, kind, size, modified, isDisplay, sha256, isCloudOnly) \
                        VALUES (?, ?, ?, ?, 5, ?, ?, ?)
                        """,
                    arguments: [p.id, connected.map { "\($0)/\(path)" } ?? path, kind, size, i == 0, "sha-\(size)", cloudID != nil])
            }
            return p.id!
        }
    }

    /// The cloud confirmed (or only has) a library file, as it was when uploaded.
    private func uploaded(_ path: String, size: Int64, confirmed: Bool = true, folder: String = "/cloud") throws {
        try index.dbPool.write { db in
            try db.execute(sql: """
                INSERT INTO upload_state(folder, path, size, modified, uploadedAt, cloudPath, cloudSize, cloudModified, isOurs, confirmedAt)
                VALUES (?, ?, ?, 5, 0, ?, ?, 5, 1, ?)
                """, arguments: [folder, path, size, path, size, confirmed ? 1.0 : nil])
        }
    }

    private func ids(_ scope: PhotoQuery.Scope) throws -> Set<Int64> {
        Set(try index.sections(for: PhotoQuery(scope: scope)).flatMap(\.photoIDs))
    }

    @Test func notInAnAlbumIsTheTopAndThePhotosFolder() throws {
        let loose = try photo("", "loose")
        let imported = try photo("Photos", "imported")
        let below = try photo("Photos/2026/05", "below")
        _ = try photo("Trip", "trip")
        _ = try photo("Photos Old", "other")  // only starts like the Photos folder
        _ = try photo("Recently Deleted", "gone")
        _ = try photo("", "phone", connected: "c1")
        #expect(try ids(.notInAlbum) == [loose, imported, below])
    }

    @Test func backedUpFollowsTheGridsCloudBadge() throws {
        let backup = CloudBackup(folder: "/cloud", covering: ["c1"])
        let both = try photo("A", "both", files: [("both.cr2", 10), ("both.jpg", 11)])
        try uploaded("A/both.cr2", size: 10)
        try uploaded("A/both.jpg", size: 11)
        let half = try photo("A", "half", files: [("half.cr2", 20), ("half.jpg", 21)])
        try uploaded("A/half.cr2", size: 20)
        let unconfirmed = try photo("A", "unconfirmed", files: [("unconfirmed.jpg", 30)])
        try uploaded("A/unconfirmed.jpg", size: 30, confirmed: false)
        let changed = try photo("A", "changed", files: [("changed.jpg", 40)])
        try uploaded("A/changed.jpg", size: 41)  // the file here isn't the one uploaded
        let otherFolder = try photo("A", "other", files: [("other.jpg", 50)])
        try uploaded("A/other.jpg", size: 50, folder: "/elsewhere")
        let onlyInCloud = try photo("A", "away", files: [("away.jpg", 60)], cloudID: "entry-1")
        // The phone's folder has the same file: its copy in the cloud.
        let covered = try photo("A", "covered", files: [("covered.jpg", 70)])
        try photo("", "phone", files: [("IMG_9.jpg", 70)], connected: "c1")
        try index.dbPool.write {
            try $0.execute(sql: "INSERT INTO file_hash(path, size, modified, sha256) VALUES ('/lib/A/covered.jpg', 70, 5, 'sha-70')")
        }
        let none = try photo("A", "none", files: [("none.jpg", 80)])
        try photo("Recently Deleted", "deleted", files: [("deleted.jpg", 90)])

        #expect(try ids(.backedUp(backup)) == [both, onlyInCloud, covered])
        #expect(try ids(.notBackedUp(backup)) == [half, unconfirmed, changed, otherFolder, none])
        #expect(try index.photoCount(in: .notBackedUp(backup)) == 5)
        // Without the phone's folder counting, its copy isn't a backup.
        #expect(try ids(.backedUp(CloudBackup(folder: "/cloud"))) == [both, onlyInCloud])

        // The same photos as the grid's cloud badge shows as in the cloud.
        let all = [both, half, unconfirmed, changed, otherFolder, onlyInCloud, covered, none]
        let badges = try index.cloudStates(ids: all, folder: backup.folder, covering: backup.covering)
        let backedUp = try ids(.backedUp(backup))
        #expect(Set(badges.keys) == backedUp)
    }

    @Test func onlyInCloudAndKeptOnThisMac() throws {
        let away = try photo("A", "away", files: [("away.jpg", 1)], cloudID: "entry-1")
        let marked = try photo("A", "marked", files: [("marked.jpg", 2)], keep: true)
        let favorite = try photo("A", "favorite", files: [("favorite.jpg", 3)], fav: true)
        let lightCraft = try photo("A", "lc", files: [("lc.jpg", 4)], lc: true)
        let edited = try photo("A", "edited", files: [("edited.jpg", 5), ("edited-edited.jpg", 6)], edit: true)
        _ = try photo("A", "plain", files: [("plain.jpg", 7)])
        _ = try photo("", "phone", files: [("IMG_1.jpg", 8)], fav: true, keep: true, cloudID: "x", connected: "c1")

        #expect(try ids(.onlyInCloud) == [away])
        #expect(try ids(.keptOnThisMac(KeepRule.Choices())) == [marked, favorite, lightCraft, edited])
        #expect(try ids(.keptOnThisMac(KeepRule.Choices(favorites: false, edited: true))) == [marked, lightCraft, edited])
        #expect(try ids(.keptOnThisMac(KeepRule.Choices(favorites: true, edited: false))) == [marked, favorite])
        #expect(try ids(.keptOnThisMac(KeepRule.Choices(favorites: false, edited: false))) == [marked])
    }

    @Test func leavingSoonIsWhatTheHoldingFolderHas() throws {
        let held = try photo("A", "held", cloudID: "entry-1")
        let other = try photo("A", "other", cloudID: "entry-2")
        _ = try photo("", "phone", cloudID: "entry-1", connected: "c1")
        #expect(try ids(.leavingSoon(["entry-1"])) == [held])
        #expect(try ids(.leavingSoon(["entry-1", "entry-2"])) == [held, other])
        #expect(try ids(.leavingSoon([])).isEmpty)
    }
}
