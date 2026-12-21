import LoupeCore
import Testing
@testable import LoupeUI

@MainActor @Suite struct SidebarSearchTests {
    @Test func examplesAreAddedAfterWhatIsTyped() {
        #expect(SearchHelp.inserting("raw", into: "") == "raw")
        #expect(SearchHelp.inserting("raw", into: "Iceland") == "Iceland raw")
        #expect(SearchHelp.inserting("raw", into: "Iceland ") == "Iceland raw")
    }

    @Test func everyExampleIsAFilter() {
        for example in SearchHelp.sections.flatMap(\.examples) {
            let search = SearchFilters.parse(example.text)
            #expect(!search.rules.isEmpty && search.words.isEmpty, "\(example.text)")
        }
    }

    @Test func aSearchWithFiltersBecomesASmartAlbum() throws {
        #expect(SmartAlbumEditing.fromSearch("Iceland trip") == nil)  // nothing but text
        #expect(SmartAlbumEditing.fromSearch("") == nil)

        let filters = try #require(SmartAlbumEditing.fromSearch(" >1.9.2026 tag:work "))
        #expect(filters.isNew && filters.note == nil)
        #expect(filters.album.name == ">1.9.2026 tag:work" && filters.album.matchAll)
        #expect(filters.album.rules == [
            SmartRule(field: .date, op: .isAfter, value: "2026-08-31"), SmartRule(field: .keyword, op: .is, value: "work"),
        ])

        // Words become "Filename contains", which the sheet says.
        let mixed = try #require(SmartAlbumEditing.fromSearch("Iceland raw"))
        #expect(mixed.album.rules == [
            SmartRule(field: .photo, op: .is, value: "raw"), SmartRule(field: .filename, op: .contains, value: "Iceland"),
        ])
        #expect(mixed.note?.contains("“Iceland”") == true)
    }

    @Test func groupsOfOnePartBecomeAnAnyMatchSmartAlbum() throws {
        let either = try #require(SmartAlbumEditing.fromSearch("fav | tag:work|>1.9.2026"))
        #expect(!either.album.matchAll && either.note == nil)
        #expect(either.album.rules == [
            SmartRule(field: .photo, op: .is, value: "favorite"), SmartRule(field: .keyword, op: .is, value: "work"),
            SmartRule(field: .date, op: .isAfter, value: "2026-08-31"),
        ])
        // A plain word is one part too: "Filename contains", which the sheet says.
        let word = try #require(SmartAlbumEditing.fromSearch("raw | Iceland"))
        #expect(!word.album.matchAll)
        #expect(word.album.rules == [
            SmartRule(field: .photo, op: .is, value: "raw"), SmartRule(field: .filename, op: .contains, value: "Iceland"),
        ])
        #expect(word.note?.contains("“Iceland”") == true)
        // One group, stray bars left out: as without `|` (all must match).
        let one = try #require(SmartAlbumEditing.fromSearch("fav raw |"))
        #expect(one.album.matchAll && one.album.rules.count == 2)
    }

    @Test func andInsideOrCantBeASmartAlbum() {
        // A smart album matches all of its rules or any one; "and" inside "or" can't be saved, so the link is off.
        #expect(SmartAlbumEditing.fromSearch("fav raw | edited") == nil)
        #expect(SmartAlbumEditing.fromSearch("1.9.2026 | fav") == nil)  // a day is two rules
        #expect(SmartAlbumEditing.unsavable("fav raw | edited") != nil)
        #expect(SmartAlbumEditing.unsavable("fav | edited") == nil)
        #expect(SmartAlbumEditing.unsavable("fav raw") == nil)
    }
}
