import Foundation
import GRDB
import Testing
import LoupeCore
@testable import LoupeIndex

/// The Search field's filters run on the index, on every photo the grid shows: the library's own, a connected phone's and
/// those only in the cloud.
@Suite struct SearchFilterQueryTests {
    private let index: LibraryIndex

    init() throws {
        index = try LibraryIndex(databaseURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("loupe-search-\(UUID().uuidString).sqlite"))
        try index.dbPool.write {
            try $0.execute(sql: "INSERT INTO connected_folder(id, name, showsInLibrary) VALUES ('phone', 'iPhone', 1)")
        }
    }

    /// Noon of a day here, as the grid groups capture dates by the Mac's calendar.
    private func noon(_ day: Int, _ month: Int, _ year: Int, hour: Int = 12) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    @discardableResult
    private func insert(
        _ folder: String, _ stem: String, _ date: Date?, rating: Int = 0, fav: Bool = false, camera: String? = nil,
        raw: Bool = false, tags: [String] = [], cloudID: String? = nil, connected: String? = nil
    ) throws -> Int64 {
        try index.dbPool.write { db in
            var p = PhotoRecord(
                locationId: "L", folderPath: folder, stem: stem, stemKey: stem.lowercased(), captureDate: date,
                addedDate: Date(timeIntervalSince1970: 0), rating: rating, isFavorite: fav, cameraModel: camera, hasRaw: raw,
                cloudID: cloudID, connectedFolder: connected)
            try p.insert(db)
            for t in tags { try db.execute(sql: "INSERT INTO photo_tag VALUES (?, ?)", arguments: [p.id, t]) }
            return p.id!
        }
    }

    private func search(_ text: String, scope: PhotoQuery.Scope = .all) throws -> Set<Int64> {
        var q = PhotoQuery(scope: scope)
        q.searchText = text
        return Set(try index.sections(for: q).flatMap(\.photoIDs))
    }

    @Test func filtersSelectOwnPhoneAndCloudOnlyPhotos() throws {
        let own = try insert("Trips/Iceland", "ice", noon(1, 9, 2026), rating: 5, fav: true, camera: "Sony A7", raw: true,
                             tags: ["work"])
        let phone = try insert("", "IMG_2041", noon(15, 9, 2026), rating: 3, camera: "iPhone 15 Pro", connected: "phone")
        let cloud = try insert("Trips/Paris", "paris", noon(31, 8, 2026), rating: 4, camera: "Sony A7", tags: ["work"],
                               cloudID: "entry-1")
        let undated = try insert("", "scan", nil)

        // Dates include their ends, by the day here.
        #expect(try search(">1.9.2026") == [own, phone])
        #expect(try search("<15.9.2026") == [own, phone, cloud])
        #expect(try search("<14.9.2026") == [own, cloud])
        #expect(try search("1.9.2026-15.9.2026") == [own, phone])
        #expect(try search("2026-09-01..2026-09-14") == [own])
        #expect(try search("1.9.2026") == [own])
        #expect(try search("9.2026") == [own, phone])
        #expect(try search("8.2026") == [cloud])
        #expect(try search("2026") == [own, phone, cloud])  // undated photos never match a date
        #expect(try search("->1.9.2026") == [cloud])
        #expect(try search("2025").isEmpty)

        #expect(try search("camera:sony") == [own, cloud])
        #expect(try search("-camera:sony") == [phone, undated])
        #expect(try search("tag:work") == [own, cloud])
        #expect(try search("-tag:work") == [phone, undated])
        #expect(try search("album:Trips") == [own, cloud])
        #expect(try search("album:\"Trips/Iceland\"") == [own])
        #expect(try search("name:img") == [phone])
        #expect(try search("rating:4+") == [own, cloud])
        #expect(try search("rating:<4") == [phone, undated])
        #expect(try search("rating:3") == [phone])
        #expect(try search("fav") == [own])
        #expect(try search("-raw") == [phone, cloud, undated])

        // Words and filters combine (AND); each word is matched on its own, anywhere the plain search looks.
        #expect(try search("sony 2026 rating:5") == [own])
        #expect(try search("Trips work") == [own, cloud])
        #expect(try search("iphone 9.2026") == [phone])
        #expect(try search("paris >1.9.2026").isEmpty)
        // A word that isn't a filter is searched as text.
        #expect(try search("31.2.2026").isEmpty)
        // Together with the view: Favorites, a connected folder, Only in the Cloud.
        #expect(try search("rating:4+", scope: .favorites) == [own])
        #expect(try search("9.2026", scope: .connectedFolder("phone")) == [phone])
        #expect(try search("camera:sony", scope: .onlyInCloud) == [cloud])
    }

    @Test func groupsAroundABarAreEitherOr() throws {
        let fav = try insert("Trips", "ice", noon(1, 9, 2026), rating: 5, fav: true, camera: "Sony A7", raw: true)
        let favPhone = try insert("", "IMG_1", noon(2, 9, 2026), fav: true, connected: "phone")
        let workPhone = try insert("", "IMG_2", noon(1, 9, 2025), tags: ["work"], connected: "phone")
        let rawOld = try insert("Old", "dsc", noon(1, 1, 2020), camera: "Sony A7", raw: true)
        let plain = try insert("", "plain", noon(1, 9, 2026))

        // Either group; inside each, everything.
        #expect(try search("fav | tag:work") == [fav, favPhone, workPhone])
        #expect(try search("fav raw | tag:work") == [fav, workPhone])
        #expect(try search("fav|2020") == [fav, favPhone, rawOld])
        #expect(try search("sony 2026 | img 2025") == [fav, workPhone])  // plain words keep their own clause
        #expect(try search("1.9.2026-2.9.2026 -fav | <2021") == [plain, rawOld])
        #expect(try search("fav | ") == [fav, favPhone])  // an empty group is left out
        #expect(try search("\"a | b\"").isEmpty)  // text, not two groups
        // Inside the view and with the toolbar filters: (one or the other) and the view and the toolbar.
        #expect(try search("raw | tag:work", scope: .favorites) == [fav])
        #expect(try search("fav | tag:work", scope: .connectedFolder("phone")) == [favPhone, workPhone])
        var q = PhotoQuery(scope: .all)
        q.searchText = "fav | tag:work | raw"
        q.minRating = 5
        #expect(Set(try index.sections(for: q).flatMap(\.photoIDs)) == [fav])
    }

    @Test func aDayRunsFromMidnightToMidnightHere() throws {
        let early = try insert("", "early", noon(1, 9, 2026, hour: 0))
        let late = try insert("", "late", Calendar.current.date(byAdding: .second, value: -1, to: noon(2, 9, 2026, hour: 0))!)
        _ = try insert("", "before", Calendar.current.date(byAdding: .second, value: -1, to: noon(1, 9, 2026, hour: 0))!)
        _ = try insert("", "next", noon(2, 9, 2026, hour: 0))
        #expect(try search("1.9.2026") == [early, late])
    }

    @Test func savingAsASmartAlbumKeepsTheSamePhotos() throws {
        let own = try insert("Trips", "IMG_1", noon(1, 9, 2026), rating: 5, camera: "Sony A7", tags: ["work"])
        let phone = try insert("", "IMG_2", noon(3, 9, 2026), rating: 4, connected: "phone")
        _ = try insert("", "IMG_3", noon(3, 10, 2026), rating: 5)
        _ = try insert("", "DSC_4", noon(2, 9, 2026), rating: 5)
        let text = "img 1.9.2026-30.9.2026 rating:4+ -tag:holiday"
        #expect(try search(text) == [own, phone])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-search-root-\(UUID().uuidString)")
        let album = SmartAlbum(name: "September", rules: SearchFilters.parse(text).smartAlbumRules)
        try SmartAlbumStore.upsert(album, root: root)
        let saved = try #require(try SmartAlbumStore.load(root: root).first)
        #expect(saved == album)
        #expect(try search("", scope: .smartAlbum(saved)) == [own, phone])
    }
}
